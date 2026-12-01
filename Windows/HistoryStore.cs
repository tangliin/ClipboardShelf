using System;
using System.Collections.Generic;
using System.IO;
using System.Drawing;
using System.Drawing.Imaging;
using System.Security.Cryptography;

namespace ClipboardShelf
{
    internal sealed class Clip
    {
        public Guid Id { get; private set; }
        public string Text { get; private set; }
        public string Name { get; private set; }
        public DateTime CopiedUtc { get; private set; }
        public bool Favorite { get; private set; }
        public int Kind { get; private set; } // 1 text, 2 link, 3 image, 4 file references
        public bool IsLink { get { return Kind == 2; } }
        public int ImageWidth { get; private set; }
        public int ImageHeight { get; private set; }
        public int ImageByteCount { get; private set; }
        internal string ImageHash { get; private set; }
        public string OcrText { get; internal set; }
        internal string OcrProfile { get; set; }
        internal long DiskBytes { get; set; }
        internal long PngBytes { get; set; }
        private string[] paths = new string[0];
        public int FileCount { get { return paths.Length; } }
        public string[] FilePaths { get { return (string[])paths.Clone(); } }

        internal static Clip ImageItem(Guid id, DateTime date, bool star, string name, int w, int h, int count, string digest)
        {
            return new Clip(id, "图片 " + w + " × " + h, date, star, name) {
                Kind = 3, ImageWidth = w, ImageHeight = h, ImageByteCount = count, ImageHash = digest };
        }

        internal static Clip FileItem(Guid id, DateTime date, bool star, string name, string[] paths)
        {
            return new Clip(id, String.Join(Environment.NewLine, paths), date, star, name) { Kind = 4, paths = (string[])paths.Clone() };
        }

        internal Clip With(Guid id, DateTime date, bool favorite, string name)
        {
            var updated = (Clip)MemberwiseClone();
            updated.Id = id; updated.CopiedUtc = date; updated.Favorite = favorite; updated.Name = name;
            return updated;
        }

        internal Clip(Guid id, string text, DateTime copiedUtc, bool favorite, string name)
        {
            Id = id;
            Text = text;
            CopiedUtc = copiedUtc;
            Favorite = favorite;
            Name = name;
            Kind = IsWebAddress(text) ? 2 : 1;
        }

        private static bool IsWebAddress(string text)
        {
            string address = text.Trim();
            if (address.StartsWith("www.", StringComparison.OrdinalIgnoreCase))
                address = "https://" + address;
            else if (!address.StartsWith("https://", StringComparison.OrdinalIgnoreCase)
                  && !address.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) return false;
            foreach (char c in address)
                if (Char.IsWhiteSpace(c) || Char.IsControl(c)) return false;
            Uri uri;
            return Uri.TryCreate(address, UriKind.Absolute, out uri) && uri.Host.Trim('.').Length > 0
                && !String.Equals(uri.Host.TrimEnd('.'), "www", StringComparison.OrdinalIgnoreCase);
        }
    }

    // The UI owns a single instance. Each record has its own atomically replaced file so one
    // clipboard change doesn't rewrite an entire month's history.
    internal sealed class HistoryStore
    {
        private const int ClipFormat = 0x31504353; // SCP1
        private const int MediaFormat = 0x31524D53; // SMR1; legacy versions only enumerate *.clip.
        internal const int MaxImageBytes = 20 * 1024 * 1024;
        internal const long MaxPixels = 40000000;
        private const int PreferencesFormat = 0x31534350; // PCS1
        private const int DigestSize = 32;
        private readonly string directory;
        private readonly string preferencesPath;
        private readonly Func<DateTime> utcNow;
        private readonly Dictionary<Guid, Clip> byId = new Dictionary<Guid, Clip>();
        private readonly Dictionary<string, Clip> byText = new Dictionary<string, Clip>(StringComparer.Ordinal);
        private readonly Dictionary<string, Clip> byImage = new Dictionary<string, Clip>(StringComparer.Ordinal);
        private readonly Dictionary<string, Clip> byFiles = new Dictionary<string, Clip>(StringComparer.Ordinal);
        private readonly SortedSet<Clip> newestFirst = new SortedSet<Clip>(new RecentFirstComparer());

        private const int OcrFormat = 0x3143524F;
        private const int CapacityFormat = 0x31504143;
        public long TotalBytes { get; private set; }
        public long ImageBytes { get; private set; }
        public long MaxBytes { get; private set; }
        internal long ImageRevision { get; private set; }
        internal bool HasImages { get { return byImage.Count != 0; } }
        public int RetentionDays { get; private set; }

        public HistoryStore(string directory) : this(directory, delegate { return DateTime.UtcNow; }) { }

        internal HistoryStore(string directory, Func<DateTime> utcNow)
        {
            this.directory = Path.GetFullPath(directory);
            this.utcNow = utcNow;
            Directory.CreateDirectory(this.directory);
            preferencesPath = Path.Combine(this.directory, "retention.dat");
            try { RetentionDays = ReadFile(preferencesPath, PreferencesFormat, reader => reader.ReadInt32()); }
            catch (FileNotFoundException) { RetentionDays = 30; }
            if (RetentionDays < 1 || RetentionDays > 3650) throw Damaged(preferencesPath);

            string capacityPath = Path.Combine(this.directory, "capacity.dat");
            try { MaxBytes = ReadFile(capacityPath, CapacityFormat, reader => reader.ReadInt64()); }
            catch (FileNotFoundException) { MaxBytes = 0; }
            if (MaxBytes < 0) throw Damaged(capacityPath);

            foreach (string path in Directory.EnumerateFiles(this.directory, "*.clip"))
            {
                Guid id;
                if (!Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "N", out id))
                    throw Damaged(path);
                Clip clip = ReadFile(path, ClipFormat, delegate(BinaryReader reader)
                {
                    long ticks = reader.ReadInt64();
                    if (ticks < 0 || ticks > DateTime.MaxValue.Ticks) throw Damaged(path);
                    bool favorite = reader.ReadBoolean();
                    string name = ReadText(reader);
                    string text = ReadText(reader);
                    if (text.Length == 0 || (!favorite && name.Length != 0)) throw Damaged(path);
                    return new Clip(id, text, new DateTime(ticks, DateTimeKind.Utc), favorite, name);
                });
                if (byText.ContainsKey(clip.Text) || byId.ContainsKey(id)) throw Damaged(path);
                Index(clip);
            }
            foreach (string path in Directory.EnumerateFiles(this.directory, "*.media"))
            {
                Guid id;
                if (!Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "N", out id)) throw Damaged(path);
                Clip clip = ReadFile(path, MediaFormat, delegate(BinaryReader reader)
                {
                    int kind = reader.ReadByte();
                    long ticks = reader.ReadInt64();
                    if (ticks < 0 || ticks > DateTime.MaxValue.Ticks) throw Damaged(path);
                    DateTime date = new DateTime(ticks, DateTimeKind.Utc);
                    bool favorite = reader.ReadBoolean();
                    string name = ReadText(reader);
                    if (kind == 3)
                    {
                        int w = reader.ReadInt32(), h = reader.ReadInt32(), size = reader.ReadInt32();
                        string digest = ReadText(reader);
                        if (!ValidSize(w,h) || size <= 0 || size > MaxImageBytes || digest.Length != 64) throw Damaged(path);
                        return Clip.ImageItem(id, date, favorite, name, w, h, size, digest);
                    }
                    int count = reader.ReadInt32();
                    if (kind != 4 || count <= 0 || count > (reader.BaseStream.Length - reader.BaseStream.Position) / 6)
                        throw Damaged(path);
                    var files = new string[count];
                    for (int k = 0; k < count; k++) files[k] = ReadText(reader);
                    if (!AbsolutePaths(files)) throw Damaged(path);
                    return Clip.FileItem(id, date, favorite, name, files);
                });
                if (byId.ContainsKey(id) || Collection(clip).ContainsKey(Key(clip))) throw Damaged(path);
                if (clip.Kind == 3) LoadOcr(clip);
                Index(clip);
            }
            foreach (string path in Directory.EnumerateFiles(this.directory, "*.ocr"))
            {
                Guid id;
                if (Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "N", out id) &&
                    (Find(id) == null || Find(id).Kind != 3)) TryRemoveDerived(path);
            }
            // A crash after writing the blob or after deleting its metadata can leave only this payload.
            foreach (string path in Directory.EnumerateFiles(this.directory, "*.clipimage"))
            {
                Guid id;
                if (Guid.TryParseExact(Path.GetFileNameWithoutExtension(path), "N", out id) && !byId.ContainsKey(id))
                    File.Delete(path);
            }
            // A process can terminate between flushing a pending file and replacing its target.
            // Only fully committed files above are authoritative.
            foreach (string path in Directory.EnumerateFiles(this.directory, "pending-*.tmp"))
            {
                string name = Path.GetFileNameWithoutExtension(path);
                Guid pendingId;
                if (name.Length == 40 && Guid.TryParseExact(name.Substring(8), "N", out pendingId))
                    File.Delete(path);
            }
            Prune();
        }

        public Clip Add(string text)
        {
            if (String.IsNullOrEmpty(text)) return null;
            Clip old;
            byText.TryGetValue(text, out old);
            return Save(new Clip(old == null ? Guid.NewGuid() : old.Id, text, CopyTime(),
                          old != null && old.Favorite, old == null ? "" : old.Name), old);
        }

        internal static bool ValidSize(int width, int height)
        {
            return width > 0 && height > 0 && (long)width * height <= MaxPixels;
        }

        internal static bool PngSize(byte[] png, out int width, out int height)
        {
            width = height = 0;
            byte[] signature = { 137,80,78,71,13,10,26,10,0,0,0,13,73,72,68,82 };
            if (png == null || png.Length < 33 || png.Length > MaxImageBytes) return false;
            for (int i = 0; i < signature.Length; i++) if (png[i] != signature[i]) return false;
            width = (png[16] << 24) | (png[17] << 16) | (png[18] << 8) | png[19];
            height = (png[20] << 24) | (png[21] << 16) | (png[22] << 8) | png[23];
            return ValidSize(width,height);
        }

        internal static bool AbsolutePaths(string[] paths)
        {
            if (paths == null || paths.Length == 0) return false;
            foreach (string value in paths)
            {
                if (String.IsNullOrWhiteSpace(value) || value.IndexOf('\0') >= 0) return false;
                string path = value;
                if (path.StartsWith(@"\\?\UNC\",StringComparison.OrdinalIgnoreCase)) path = @"\\" + path.Substring(8);
                else if (path.StartsWith(@"\\?\",StringComparison.Ordinal)) path = path.Substring(4);
                bool drive = path.Length >= 3 && ((path[0] >= 'A' && path[0] <= 'Z') || (path[0] >= 'a' && path[0] <= 'z'))
                    && path[1] == ':' && (path[2] == '\\' || path[2] == '/');
                int share = path.StartsWith(@"\\",StringComparison.Ordinal) ? path.IndexOf('\\',2) : -1;
                bool unc = share > 2 && share < path.Length - 1 && path[share+1] != '\\'
                    && path.Substring(2,share-2) != "." && path.Substring(2,share-2) != "..";
                if (!drive && !unc) return false;
            }
            return true;
        }

        private static string Digest(byte[] value)
        {
            using (var sha = SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(value)).Replace("-", "");
        }

        public byte[] ReadImage(Clip clip)
        {
            if (clip == null || clip.Kind != 3) throw new InvalidOperationException("该记录没有图片。");
            string path = ImagePath(clip.Id);
            // A thumbnail reader may overlap deletion, retention cleanup or atomic image repair.
            using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
            {
                if (stream.Length != clip.ImageByteCount || stream.Length > MaxImageBytes) throw Damaged(path);
                using (var reader = new BinaryReader(stream))
                {
                    byte[] bytes = reader.ReadBytes(clip.ImageByteCount);
                    if (bytes.Length != clip.ImageByteCount || Digest(bytes) != clip.ImageHash) throw Damaged(path);
                    return bytes;
                }
            }
        }

        public Clip AddImage(byte[] png)
        {
            int w, h;
            if (!PngSize(png,out w,out h)) throw new InvalidDataException("图片超过大小限制或不是有效的 PNG。");
            string digest = Digest(png);
            Clip old;
            if (byImage.TryGetValue(digest, out old))
            {
                // Leave an existing, intact payload in place when recopying or renaming.
                string existing = ImagePath(old.Id);
                if (!IntactImage(existing,png.Length,digest)) WriteImage(existing,png);
                return Save(old.With(old.Id,CopyTime(),old.Favorite,old.Name),old);
            }
            using (var stream = new MemoryStream(png,false))
            using (var image = Image.FromStream(stream,false,true))
                if (image.RawFormat.Guid != ImageFormat.Png.Guid || image.Width != w || image.Height != h)
                    throw new InvalidDataException("图片格式不正确。");
            Clip clip = Clip.ImageItem(Guid.NewGuid(),CopyTime(),false,"",w,h,png.Length,digest);
            string path = ImagePath(clip.Id);
            WriteImage(path,png);
            try { return Save(clip,null); }
            catch
            {
                if (!File.Exists(ClipPath(clip))) File.Delete(path);
                throw;
            }
        }

        private static bool IntactImage(string path, int size, string digest)
        {
            if (!File.Exists(path)) return false;
            using (var input = File.OpenRead(path))
            using (var sha = SHA256.Create())
                return input.Length == size && BitConverter.ToString(sha.ComputeHash(input)).Replace("-","") == digest;
        }

        private void WriteImage(string path, byte[] bytes)
        {
            string temp = Path.Combine(directory,"pending-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (var stream = new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None))
                { stream.Write(bytes,0,bytes.Length); stream.Flush(true); }
                if (File.Exists(path)) File.Replace(temp,path,null);
                else File.Move(temp,path);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }

        public Clip AddFiles(string[] paths)
        {
            if (!AbsolutePaths(paths)) throw new InvalidDataException("文件记录必须包含完整路径。");
            Clip old;
            if (byFiles.TryGetValue(String.Join("\0", paths),out old))
                return Save(old.With(old.Id,CopyTime(),old.Favorite,old.Name),old);
            return Save(Clip.FileItem(Guid.NewGuid(),CopyTime(),false,"",paths),null);
        }

        // Wall-clock samples can repeat for several clipboard revisions. Keep their arrival order
        // within the clock tick, while respecting a real clock correction and the user's dates.
        private DateTime CopyTime()
        {
            DateTime now = utcNow();
            var newest = newestFirst.Min;
            if (newest == null) return now;
            long delta = newest.CopiedUtc.Ticks - now.Ticks;
            return delta >= 0 && delta < TimeSpan.TicksPerMillisecond && newest.CopiedUtc != DateTime.MaxValue
                ? newest.CopiedUtc.AddTicks(1) : now;
        }

        internal void MarkCopied(Guid id)
        {
            Clip current = Find(id);
            if (current != null) Save(current.With(id, CopyTime(), current.Favorite, current.Name), current);
        }

        public void SetFavorite(Guid id, bool favorite, string name)
        {
            Clip old;
            if (!byId.TryGetValue(id, out old)) return;
            name = favorite ? (name ?? "").Trim() : "";
            if (!favorite && old.CopiedUtc < Cutoff()) { Delete(id); return; }
            if (old.Favorite == favorite && old.Name == name) return;
            Save(old.With(id, old.CopiedUtc, favorite, name), old);
        }

        public void SetRetentionDays(int days)
        {
            if (days < 1 || days > 3650) throw new ArgumentOutOfRangeException("days");
            if (days != RetentionDays)
            {
                WriteFile(preferencesPath, PreferencesFormat, writer => writer.Write(days));
                RetentionDays = days;
            }
            Prune();
        }

        public void Delete(Guid id)
        {
            Clip clip;
            if (!byId.TryGetValue(id, out clip)) return;
            File.Delete(ClipPath(clip));
            Unindex(clip);
            if (clip.Kind == 3)
            {
                try { File.Delete(ImagePath(id)); }
                finally { File.Delete(OcrPath(id)); }
            }
        }

        public void Prune()
        {
            DateTime cutoff = Cutoff();
            var expired = new List<Guid>();
            foreach (Clip clip in newestFirst.Reverse())
            {
                if (clip.CopiedUtc >= cutoff) break;
                if (!clip.Favorite) expired.Add(clip.Id);
            }
            foreach (Guid id in expired) Delete(id);
            EnforceCapacity();
        }

        public Clip Find(Guid id)
        {
            Clip clip;
            return byId.TryGetValue(id, out clip) ? clip : null;
        }

        public void SetMaxBytes(long bytes)
        {
            if (bytes < 0) throw new ArgumentOutOfRangeException("bytes");
            if (bytes != MaxBytes)
            {
                WriteFile(Path.Combine(directory, "capacity.dat"), CapacityFormat, writer => writer.Write(bytes));
                MaxBytes = bytes;
            }
            EnforceCapacity();
        }

        private void EnforceCapacity()
        {
            if (MaxBytes == 0 || TotalBytes <= MaxBytes) return;
            long remaining = TotalBytes;
            var victims = new List<Guid>();
            foreach (Clip clip in newestFirst.Reverse())
            {
                if (clip.Favorite) continue;
                victims.Add(clip.Id);
                remaining -= clip.DiskBytes;
                if (remaining <= MaxBytes) break;
            }
            foreach (Guid id in victims) Delete(id);
        }

        private string OcrPath(Guid id) { return Path.Combine(directory, id.ToString("N") + ".ocr"); }

        private void LoadOcr(Clip clip)
        {
            string path = OcrPath(clip.Id);
            var file = new FileInfo(path);
            if (!file.Exists) return;
            try
            {
                // A derived text file cannot plausibly contain more characters than pixels.
                // Allow fixed header overhead even for a one-pixel image.
                if (file.Length > 4096L + 2L * clip.ImageWidth * clip.ImageHeight) throw Damaged(path);
                ReadFile(path, OcrFormat, delegate(BinaryReader reader) {
                    if (ReadText(reader) != clip.ImageHash) throw Damaged(path);
                    string profile = ReadText(reader);
                    string text = ReadText(reader);
                    if (profile.Length == 0 || profile.Length > 256) throw Damaged(path);
                    clip.OcrText = text; clip.OcrProfile = profile;
                    return true;
                });
            }
            catch (InvalidDataException)
            {
                // Only the derived index is expendable. Keep the image and rebuild on a later idle pass.
                clip.OcrText = clip.OcrProfile = null;
                TryRemoveDerived(path);
            }
            catch (IOException) { clip.OcrText = clip.OcrProfile = null; }
            catch (UnauthorizedAccessException) { clip.OcrText = clip.OcrProfile = null; }
        }

        private static void TryRemoveDerived(string path)
        {
            try { File.Delete(path); }
            catch (IOException) { } // A sharing lock can clear before the next startup sweep.
            catch (UnauthorizedAccessException) { }
        }

        internal Queue<Clip> PendingOcr(string profile, ISet<Guid> skipped)
        {
            var pending = new Queue<Clip>();
            foreach (Clip clip in newestFirst)
                if (clip.Kind == 3 && clip.OcrProfile != profile && !skipped.Contains(clip.Id)) pending.Enqueue(clip);
            return pending;
        }

        internal bool SetOcrText(Guid id, string digest, string text, string profile = "local")
        {
            Clip clip = Find(id);
            if (clip == null || clip.Kind != 3 || clip.ImageHash != digest) return false;
            if (text == null || String.IsNullOrEmpty(profile) || profile.Length > 256) throw new ArgumentException();
            WriteFile(OcrPath(id), OcrFormat, delegate(BinaryWriter writer) {
                WriteText(writer, digest); WriteText(writer, profile); WriteText(writer, text);
            });
            clip.OcrText = text;
            clip.OcrProfile = profile;
            TotalBytes -= clip.DiskBytes; ImageBytes -= clip.PngBytes;
            Measure(clip);
            EnforceCapacity();
            return true;
        }

        public List<Clip> Search(string query, DateTime? fromLocal, DateTime? untilLocal, bool favoritesOnly, int kind, int limit = Int32.MaxValue)
        {
            if (limit < 1) throw new ArgumentOutOfRangeException("limit");
            DateTime from = fromLocal.HasValue ? fromLocal.Value.ToUniversalTime() : DateTime.MinValue;
            DateTime until = untilLocal.HasValue ? untilLocal.Value.ToUniversalTime() : DateTime.MaxValue;
            DateTime cutoff = Cutoff();
            var search = new ResultSearch(query);
            var results = new List<Clip>();
            foreach (Clip clip in newestFirst)
            {
                if (clip.CopiedUtc < from) break;
                if (clip.CopiedUtc >= until || (!clip.Favorite && (favoritesOnly || clip.CopiedUtc < cutoff))) continue;
                if (kind != 0 && clip.Kind != kind) continue;
                if (!search.Matches(clip.Text, clip.Name, clip.OcrText)) continue;
                results.Add(clip);
                if (results.Count == limit) break;
            }
            return results;
        }

        private DateTime Cutoff() { return utcNow().AddDays(-RetentionDays); }
        private string ClipPath(Clip clip) { return Path.Combine(directory,clip.Id.ToString("N") + (clip.Kind < 3 ? ".clip" : ".media")); }
        private string ImagePath(Guid id) { return Path.Combine(directory,id.ToString("N") + ".clipimage"); }

        private Dictionary<string, Clip> Collection(Clip clip) { return clip.Kind == 3 ? byImage : clip.Kind == 4 ? byFiles : byText; }
        private static string Key(Clip clip)
        {
            return clip.Kind == 3 ? clip.ImageHash : clip.Kind == 4 ? String.Join("\0",clip.FilePaths) : clip.Text;
        }

        private sealed class RecentFirstComparer : IComparer<Clip>
        {
            public int Compare(Clip a, Clip b)
            {
                int order = b.CopiedUtc.CompareTo(a.CopiedUtc);
                return order == 0 ? a.Id.CompareTo(b.Id) : order;
            }
        }

        private static long FileBytes(string path)
        {
            var file = new FileInfo(path);
            return file.Exists ? file.Length : 0;
        }

        private void Measure(Clip clip)
        {
            clip.PngBytes = clip.Kind == 3 ? FileBytes(ImagePath(clip.Id)) : 0;
            clip.DiskBytes = FileBytes(ClipPath(clip)) + clip.PngBytes +
                (clip.Kind == 3 ? FileBytes(OcrPath(clip.Id)) : 0);
            TotalBytes += clip.DiskBytes;
            ImageBytes += clip.PngBytes;
        }

        private void Index(Clip clip)
        {
            byId.Add(clip.Id, clip);
            Collection(clip).Add(Key(clip), clip);
            newestFirst.Add(clip);
            if (clip.Kind == 3) ImageRevision++;
            Measure(clip);
        }

        private void Unindex(Clip clip)
        {
            TotalBytes -= clip.DiskBytes; ImageBytes -= clip.PngBytes;
            byId.Remove(clip.Id);
            Collection(clip).Remove(Key(clip));
            newestFirst.Remove(clip);
            if (clip.Kind == 3) ImageRevision++;
        }

        private Clip Save(Clip clip, Clip old)
        {
            WriteFile(ClipPath(clip), clip.Kind < 3 ? ClipFormat : MediaFormat, delegate(BinaryWriter writer)
            {
                if (clip.Kind >= 3) writer.Write((byte)clip.Kind);
                writer.Write(clip.CopiedUtc.Ticks);
                writer.Write(clip.Favorite);
                WriteText(writer, clip.Name);
                if (clip.Kind == 3)
                {
                    writer.Write(clip.ImageWidth); writer.Write(clip.ImageHeight); writer.Write(clip.ImageByteCount);
                    WriteText(writer,clip.ImageHash);
                }
                else if (clip.Kind == 4)
                {
                    var paths = clip.FilePaths;
                    writer.Write(paths.Length);
                    foreach (string path in paths) WriteText(writer,path);
                }
                else WriteText(writer, clip.Text);
            });
            if (old != null) Unindex(old);
            Index(clip);
            EnforceCapacity();
            return Find(clip.Id);
        }

        // Store exact UTF-16 code units, including NULs, surrogate pairs and unpaired surrogates.
        private static void WriteText(BinaryWriter writer, string text)
        {
            writer.Write(text.Length);
            foreach (char c in text) writer.Write((ushort)c);
        }

        private static string ReadText(BinaryReader reader)
        {
            int length = reader.ReadInt32();
            if (length < 0 || length > (reader.BaseStream.Length - reader.BaseStream.Position) / 2)
                throw new EndOfStreamException();
            var chars = new char[length];
            for (int i = 0; i < length; i++) chars[i] = (char)reader.ReadUInt16();
            return new string(chars);
        }

        private static InvalidDataException Damaged(string path)
        {
            return new InvalidDataException("历史库文件损坏或格式不支持：" + Path.GetFileName(path));
        }

        private static T ReadFile<T>(string path, int format, Func<BinaryReader, T> read)
        {
            byte[] bytes = File.ReadAllBytes(path);
            int length = bytes.Length - DigestSize;
            if (length < sizeof(int)) throw Damaged(path);
            using (var sha = SHA256.Create())
            {
                byte[] digest = sha.ComputeHash(bytes, 0, length);
                for (int i = 0; i < digest.Length; ++i)
                    if (digest[i] != bytes[length + i]) throw Damaged(path);
            }
            using (var stream = new MemoryStream(bytes, 0, length, false))
            using (var reader = new BinaryReader(stream))
            {
                try
                {
                    if (reader.ReadInt32() != format) throw Damaged(path);
                    T value = read(reader);
                    if (stream.Position != length) throw Damaged(path);
                    return value;
                }
                catch (EndOfStreamException) { throw Damaged(path); }
            }
        }

        private void WriteFile(string target, int format, Action<BinaryWriter> write)
        {
            string temp = Path.Combine(directory, "pending-" + Guid.NewGuid().ToString("N") + ".tmp");
            try
            {
                using (var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.ReadWrite, FileShare.None))
                using (var writer = new BinaryWriter(stream))
                using (var sha = SHA256.Create())
                {
                    writer.Write(format);
                    write(writer);
                    writer.Flush();
                    stream.Position = 0;
                    byte[] digest = sha.ComputeHash(stream);
                    stream.Write(digest, 0, digest.Length);
                    stream.Flush(true);
                }
                if (File.Exists(target)) File.Replace(temp, target, null);
                else File.Move(temp, target);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
    }
}
