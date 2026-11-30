using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Threading;

namespace ClipboardShelf
{
    // Only the worker reads the original. Painting and cache eviction both run on the UI thread.
    internal sealed class ImageThumbnails : IDisposable
    {
        internal const int MaxEdge = 128;
        internal const int Capacity = 64; // At most 4 MiB of 32-bit thumbnail pixels.

        private sealed class Entry
        {
            public string Digest;
            public int Edge;
            public Bitmap Pixels;
            public long LastUsed;
        }

        private sealed class Job
        {
            public Clip Clip;
            public int Edge;
            public volatile bool Cancelled;
            public bool Done;
            public Bitmap Result;
        }

        private readonly Func<Clip, byte[]> read;
        private readonly Dictionary<Guid, Entry> entries = new Dictionary<Guid, Entry>();
        private readonly object gate = new object();
        private Job current;
        private long clock;
        private bool disposed;

        internal ImageThumbnails(Func<Clip, byte[]> read)
        {
            this.read = read;
        }

        internal bool TryGet(Clip clip, int maxEdge, out Bitmap image)
        {
            Entry hit;
            image = null;
            if (!entries.TryGetValue(clip.Id, out hit) || hit.Digest != clip.ImageHash || hit.Edge != maxEdge)
                return false;
            hit.LastUsed = ++clock;
            image = hit.Pixels;
            return true; // A failed read is cached too; row painting can keep its fallback icon.
        }

        // The full visible set is supplied afresh; there is no backlog of offscreen requests.
        internal bool Advance(List<Clip> visibleImages, int edge, out Guid? changed)
        {
            changed = null;
            if (disposed) return false;
            lock (gate)
            {
                if (current != null)
                {
                    Job old = current;
                    if (old.Edge != edge || !visibleImages.Exists(delegate(Clip clip) {
                        return clip.Id == old.Clip.Id && clip.ImageHash == old.Clip.ImageHash;
                    })) CancelLocked();
                    if (!old.Done) return true;
                    current = null;
                    if (!old.Cancelled)
                    {
                        Put(old);
                        changed = old.Clip.Id;
                    }
                }
            }

            Clip missing = null;
            foreach (Clip clip in visibleImages)
            {
                Bitmap cached;
                if (!TryGet(clip, edge, out cached) && missing == null) missing = clip;
            }
            if (missing == null) return false;
            var next = new Job { Clip = missing, Edge = edge };
            lock (gate) { current = next; }
            ThreadPool.QueueUserWorkItem(delegate { Read(next); });
            return true;
        }

        private void Read(Job job)
        {
            Bitmap result = null;
            try
            {
                if (!job.Cancelled)
                {
                    byte[] bytes = read(job.Clip);
                    if (!job.Cancelled) result = Render(bytes, job.Edge);
                }
            }
            // ReadImage reports deleted/damaged files. GDI+ also reports invalid input as
            // ArgumentException, ExternalException or OutOfMemoryException. Keep the row usable.
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            catch (System.Security.SecurityException) { }
            catch (InvalidDataException) { }
            catch (ArgumentException) { }
            catch (System.Runtime.InteropServices.ExternalException) { }
            catch (OutOfMemoryException) { }
            finally
            {
                lock (gate)
                {
                    if (job.Cancelled && result != null) result.Dispose();
                    else job.Result = result;
                    job.Done = true;
                }
            }
        }

        internal static Bitmap Render(byte[] png, int maxEdge)
        {
            int w, h;
            if (!HistoryStore.PngSize(png, out w, out h)) throw new InvalidDataException("图片尺寸或格式无效。");
            if (maxEdge < 1 || maxEdge > MaxEdge) throw new ArgumentOutOfRangeException("maxEdge");
            double scale = Math.Min(1d, (double)maxEdge / Math.Max(w, h));
            int width = Math.Max(1, (int)Math.Round(w * scale));
            int height = Math.Max(1, (int)Math.Round(h * scale));
            using (var stream = new MemoryStream(png, false))
            using (var original = Image.FromStream(stream, false, false))
            {
                if (original.Width != w || original.Height != h) throw new InvalidDataException("图片尺寸不一致。");
                var result = new Bitmap(width, height, PixelFormat.Format32bppPArgb);
                try
                {
                    using (Graphics graphics = Graphics.FromImage(result))
                    using (var attributes = new ImageAttributes())
                    {
                        graphics.CompositingMode = CompositingMode.SourceCopy;
                        graphics.InterpolationMode = InterpolationMode.HighQualityBicubic;
                        graphics.PixelOffsetMode = PixelOffsetMode.HighQuality;
                        attributes.SetWrapMode(WrapMode.TileFlipXY);
                        graphics.DrawImage(original, new Rectangle(0, 0, width, height),
                            0, 0, w, h, GraphicsUnit.Pixel, attributes);
                    }
                    return result;
                }
                catch { result.Dispose(); throw; }
            }
        }

        private void Put(Job job)
        {
            if (!entries.ContainsKey(job.Clip.Id) && entries.Count == Capacity)
            {
                Guid oldest = Guid.Empty;
                long stamp = Int64.MaxValue;
                foreach (var pair in entries)
                    if (pair.Value.LastUsed < stamp) { stamp = pair.Value.LastUsed; oldest = pair.Key; }
                Remove(oldest);
            }
            Remove(job.Clip.Id);
            entries[job.Clip.Id] = new Entry { Digest = job.Clip.ImageHash, Edge = job.Edge,
                LastUsed = ++clock, Pixels = job.Result };
            job.Result = null;
        }

        private void Remove(Guid id)
        {
            Entry previous;
            if (!entries.TryGetValue(id, out previous)) return;
            entries.Remove(id);
            if (previous.Pixels != null) previous.Pixels.Dispose();
        }

        private void CancelLocked()
        {
            if (current == null) return;
            current.Cancelled = true;
            if (current.Result != null) { current.Result.Dispose(); current.Result = null; }
        }

        internal void Clear()
        {
            lock (gate) { CancelLocked(); }
            foreach (Entry entry in entries.Values)
                if (entry.Pixels != null) entry.Pixels.Dispose();
            entries.Clear();
        }

        public void Dispose()
        {
            disposed = true;
            Clear();
        }
    }
}
