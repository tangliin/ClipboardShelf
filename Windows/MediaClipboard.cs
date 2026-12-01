using System;
using System.Collections.Specialized;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal sealed class CapturedItem
    {
        internal string Text;
        internal byte[] Png;
        internal string[] Paths;
        internal Clip Save(HistoryStore store)
        {
            if (Paths != null) return store.AddFiles(Paths);
            if (Png != null) return store.AddImage(Png);
            return String.IsNullOrEmpty(Text) ? null : store.Add(Text);
        }
    }

    internal static class MediaClipboard
    {
        private static readonly uint[] pngFormats = Register("PNG", "image/png");
        private static readonly uint[] jpegFormats = Register("JFIF", "image/jpeg");
        private static uint[] Register(params string[] names)
        {
            return Array.ConvertAll(names, delegate(string name) { return Native.RegisterClipboardFormat(name); });
        }

        // These formats are read only after the owner marker and all privacy markers have been checked.
        private static readonly uint[] imageFormats = { pngFormats[0], pngFormats[1], 17, 8, jpegFormats[0], jpegFormats[1] };

        internal static bool IsImageOffered()
        {
            return Native.IsClipboardFormatAvailable(2) || Array.Exists(imageFormats,Native.IsClipboardFormatAvailable);
        }

        // Take a bounded snapshot under the clipboard lock. Decoding/encoding happens after CloseClipboard.
        [DllImport("user32.dll")]
        private static extern uint EnumClipboardFormats(uint previous);

        private static uint FirstDib()
        {
            // Prefer the producer's DIB over a conversion synthesized by Windows.
            for (uint format = EnumClipboardFormats(0); format != 0; format = EnumClipboardFormats(format))
                if (format == 8 || format == 17) return format;
            return 17;
        }

        internal static Func<byte[]> NextOpenImage(ref int cursor)
        {
            while (cursor < imageFormats.Length)
            {
                int index = cursor++;
                uint format = imageFormats[index];
                bool dib = format == 17 || format == 8;
                if (dib)
                {
                    uint first = FirstDib();
                    format = index == 2 ? first : first == 8 ? 17u : 8u;
                }
                if (!Native.IsClipboardFormatAvailable(format)) continue;
                byte[] source = Bytes(format,dib ? HistoryStore.MaxPixels * 4 + 65536 : HistoryStore.MaxImageBytes);
                if (source == null) continue;
                return delegate
                {
                    if (dib) return DecodeDib(source);
                    int w, h;
                    bool png = index < 2;
                    if (!(png ? HistoryStore.PngSize(source,out w,out h) : JpegSize(source,out w,out h))) return null;
                    return ReadEncoded(source,w,h,png);
                };
            }
            return null;
        }

        private static byte[] Bytes(uint format, long limit)
        {
            IntPtr data = Native.GetClipboardData(format);
            if (data == IntPtr.Zero) return null;
            ulong size = Native.GlobalSize(data).ToUInt64();
            if (size == 0 || size > (ulong)limit || size > Int32.MaxValue) return null;
            IntPtr pointer = Native.GlobalLock(data);
            if (pointer == IntPtr.Zero) return null;
            try { var bytes = new byte[(int)size]; Marshal.Copy(pointer,bytes,0,bytes.Length); return bytes; }
            finally { Native.GlobalUnlock(data); }
        }

        internal static string[] ReadPaths(IntPtr drop)
        {
            if (drop == IntPtr.Zero) return null;
            ulong size = Native.GlobalSize(drop).ToUInt64();
            if (size < 22 || size > Int32.MaxValue) return null;
            IntPtr ptr = Native.GlobalLock(drop);
            if (ptr == IntPtr.Zero) return null;
            try
            {
                // DROPFILES starts with a byte offset, POINT, fNC, fWide, followed by a double-NUL list.
                int start = Marshal.ReadInt32(ptr);
                bool wide = Marshal.ReadInt32(ptr,16) != 0;
                int step = wide ? 2 : 1;
                if (start < 20 || start >= (int)size || (wide && (start & 1) != 0)) return null;
                var paths = new List<string>();
                for (int i = start; i <= (int)size - step; i += step)
                {
                    if (wide ? Marshal.ReadInt16(ptr,i) != 0 : Marshal.ReadByte(ptr,i) != 0) continue;
                    if (i == start)
                    {
                        var group = paths.ToArray();
                        return HistoryStore.AbsolutePaths(group) ? group : null;
                    }
                    int count = (i-start)/step;
                    if (count > 32767) return null;
                    paths.Add(wide ? Marshal.PtrToStringUni(IntPtr.Add(ptr,start),count)
                                   : Marshal.PtrToStringAnsi(IntPtr.Add(ptr,start),count));
                    start = i + step;
                }
                return null; // A missing terminator invalidates the whole group, including earlier entries.
            }
            finally { Native.GlobalUnlock(drop); }
        }

        private static bool JpegSize(byte[] data, out int w, out int h)
        {
            w = h = 0;
            if (data == null || data.Length < 4 || data[0] != 255 || data[1] != 216) return false;
            int i = 2;
            while (i + 4 <= data.Length)
            {
                if (data[i++] != 255) return false;
                while (i < data.Length && data[i] == 255) i++;
                if (i + 3 > data.Length) return false;
                int marker = data[i++];
                if (marker == 218 || marker == 217) return false;
                int length = (data[i] << 8) + data[i+1];
                if (length < 2 || length > data.Length - i) return false;
                if (marker >= 192 && marker <= 207 && marker != 196 && marker != 200 && marker != 204)
                {
                    if (length < 8) return false;
                    h = (data[i+3] << 8) + data[i+4]; w = (data[i+5] << 8) + data[i+6];
                    return HistoryStore.ValidSize(w,h);
                }
                i += length;
            }
            return false;
        }

        private static byte[] ReadEncoded(byte[] bytes, int width, int height, bool png)
        {
            try
            {
                using (var stream = new MemoryStream(bytes,false))
                using (var image = Image.FromStream(stream,false,true))
                {
                    if (image.Width != width || image.Height != height ||
                        image.RawFormat.Guid != (png ? ImageFormat.Png.Guid : ImageFormat.Jpeg.Guid)) return null;
                    return png ? bytes : Encode(image);
                }
            }
            catch (ArgumentException) { return null; }
            catch (ExternalException) { return null; }
            catch (OutOfMemoryException) { return null; } // GDI+ also reports invalid encoded data this way.
        }

        private sealed class PngStream : MemoryStream
        {
            public override void Write(byte[] buffer, int offset, int count)
            {
                if (Position + count > HistoryStore.MaxImageBytes) throw new IOException("图片超过 20 MiB。");
                base.Write(buffer,offset,count);
            }
        }

        private static byte[] Encode(Image image)
        {
            using (var png = new PngStream())
            {
                try { image.Save(png,ImageFormat.Png); }
                catch (IOException) { return null; }
                return png.Length <= HistoryStore.MaxImageBytes ? png.ToArray() : null;
            }
        }

        internal static byte[] DecodeDib(byte[] dib)
        {
            if (dib == null || dib.Length < 40) return null;
            int header = BitConverter.ToInt32(dib,0);
            if ((header != 40 && header != 52 && header != 56 && header != 108 && header != 124) || header > dib.Length) return null;
            int w = BitConverter.ToInt32(dib,4), signedHeight = BitConverter.ToInt32(dib,8);
            if (signedHeight == Int32.MinValue) return null;
            int h = Math.Abs(signedHeight), bits = BitConverter.ToUInt16(dib,14), mode = BitConverter.ToInt32(dib,16);
            if (!HistoryStore.ValidSize(w,h) || BitConverter.ToUInt16(dib,12) != 1 ||
                (bits != 1 && bits != 4 && bits != 8 && bits != 16 && bits != 24 && bits != 32) ||
                (mode != 0 && mode != 3 && mode != 6) || (mode != 0 && bits != 16 && bits != 32)) return null;
            uint colors = BitConverter.ToUInt32(dib,32);
            if (colors > (bits <= 8 ? 1u << bits : 256u)) return null;
            if (colors == 0 && bits <= 8) colors = 1u << bits;
            int masks = mode == 0 ? 0 : mode == 6 ? 16 : 12;
            if (header != 40 && header < 40 + masks) return null;
            int start = header + (header == 40 ? masks : 0) + (int)colors * 4;
            int stride = (int)(((long)w * bits + 31) / 32 * 4);
            long total = (long)stride * h;
            if (header == 124 && BitConverter.ToUInt32(dib,112) == (uint)start)
            {
                uint profile = BitConverter.ToUInt32(dib,116);
                if (profile > dib.Length - start) return null;
                start += (int)profile;
            }
            if (start < 0 || total > dib.Length - start) return null;
            try
            {
                bool bgra = bits == 32 && (mode == 0 || (BitConverter.ToUInt32(dib,40) == 0xff0000 &&
                    BitConverter.ToUInt32(dib,44) == 0xff00 && BitConverter.ToUInt32(dib,48) == 0xff));
                if (bgra)
                {
                    bool alpha = header >= 56 || (header == 40 && masks == 16);
                    alpha = alpha && BitConverter.ToUInt32(dib,52) == 0xff000000;
                    // For BI_RGB the fourth byte is reserved; some producers use it for real alpha.
                    if (!alpha && mode == 0)
                        for (int i = start + 3; i < start + total && !alpha; i += 4) alpha = dib[i] != 0;
                    if (!alpha)
                        for (int i = start + 3; i < start + total; i += 4) dib[i] = 255;
                    using (var bmp = new Bitmap(w,h,PixelFormat.Format32bppArgb))
                    {
                        var locked = bmp.LockBits(new Rectangle(0,0,w,h),ImageLockMode.WriteOnly,PixelFormat.Format32bppArgb);
                        try
                        {
                            for (int y = 0; y < h; y++)
                                Marshal.Copy(dib,start + (signedHeight < 0 ? y : h-y-1) * stride,
                                    IntPtr.Add(locked.Scan0,y * locked.Stride), w * 4);
                        }
                        finally { bmp.UnlockBits(locked); }
                        return Encode(bmp);
                    }
                }
                // Build a plain BMP. Copy palette/masks, never external ICC profile paths.
                int info = 40 + (mode == 0 ? 0 : 12) + (int)colors * 4;
                using (var stream = new MemoryStream())
                using (var writer = new BinaryWriter(stream))
                {
                    writer.Write((ushort)0x4d42); writer.Write(14 + info + (int)total); writer.Write(0); writer.Write(14 + info);
                    writer.Write(40); writer.Write(w); writer.Write(signedHeight); writer.Write((ushort)1); writer.Write((ushort)bits);
                    writer.Write(mode == 0 ? 0 : 3); writer.Write((int)total); writer.Write(0); writer.Write(0); writer.Write(colors); writer.Write(0);
                    if (mode != 0) writer.Write(dib,40,12);
                    if (colors > 0) writer.Write(dib,header + (header == 40 ? masks : 0),(int)colors * 4);
                    writer.Write(dib,start,(int)total); stream.Position = 0;
                    using (var bmp = new Bitmap(stream)) return Encode(bmp);
                }
            }
            catch (ArgumentException) { return null; }
            catch (ExternalException) { return null; }
            catch (OutOfMemoryException) { return null; }
        }

        internal static byte[] DibV5(Bitmap bitmap)
        {
            int w = bitmap.Width, h = bitmap.Height;
            if (!HistoryStore.ValidSize(w,h)) throw new InvalidDataException("图片尺寸超过限制。");
            if (bitmap.PixelFormat != PixelFormat.Format32bppArgb)
            {
                using (var normalized = new Bitmap(w,h,PixelFormat.Format32bppArgb))
                {
                    using (var graphics = Graphics.FromImage(normalized))
                    {
                        graphics.CompositingMode = System.Drawing.Drawing2D.CompositingMode.SourceCopy;
                        graphics.DrawImageUnscaled(bitmap,0,0);
                    }
                    return DibV5(normalized);
                }
            }
            byte[] dib = new byte[124 + checked(w*h*4)];
            using (var header = new BinaryWriter(new MemoryStream(dib)))
            {
                header.Write(124); header.Write(w); header.Write(-h); header.Write((ushort)1); header.Write((ushort)32);
                header.Write(3); header.Write(w*h*4); header.Write(0); header.Write(0); header.Write(0); header.Write(0);
                header.Write(0xff0000); header.Write(0xff00); header.Write(0xff); header.Write(0xff000000u);
                header.Write(0x73524742); // LCS_sRGB
            }
            var locked = bitmap.LockBits(new Rectangle(0,0,w,h), ImageLockMode.ReadOnly,PixelFormat.Format32bppArgb);
            try
            {
                for (int y = 0; y < h; y++) Marshal.Copy(IntPtr.Add(locked.Scan0,y*locked.Stride),dib,124+y*w*4,w*4);
            }
            finally { bitmap.UnlockBits(locked); }
            return dib;
        }

        internal static byte[] WriteText(string text)
        {
            var data = new DataObject();
            byte[] nonce = Guid.NewGuid().ToByteArray();
            using (var marker = new MemoryStream(nonce, false))
            {
                data.SetData(ClipboardReader.OwnFormat, false, marker);
                data.SetText(text, TextDataFormat.UnicodeText);
                Clipboard.SetDataObject(data, true, 4, 35);
            }
            return nonce;
        }

        internal static byte[] Write(HistoryStore store, Clip clip)
        {
            if (clip.Kind < 3) return WriteText(clip.Text);
            var data = new DataObject();
            byte[] nonce = Guid.NewGuid().ToByteArray();
            using (var marker = new MemoryStream(nonce,false))
            {
                data.SetData(ClipboardReader.OwnFormat, false, marker);
                if (clip.Kind == 3)
                {
                    byte[] png = store.ReadImage(clip);
                    using (var original = new MemoryStream(png,false))
                    using (var bitmap = new Bitmap(original))
                    using (var dib = new MemoryStream(DibV5(bitmap),false))
                    {
                        original.Position = 0;
                        data.SetData("PNG",false,original);
                        data.SetData(DataFormats.GetFormat(17).Name,false,dib);
                        data.SetData(DataFormats.Bitmap,false,bitmap); // Expose CF_BITMAP to legacy image consumers as well.
                        Clipboard.SetDataObject(data,true,4,35);
                    }
                }
                else
                {
                    string[] paths = clip.FilePaths;
                    var group = new StringCollection();
                    foreach (string path in paths)
                    {
                        if (!File.Exists(path) && !Directory.Exists(path))
                            throw new FileNotFoundException("该组中有文件或文件夹已移动或无法访问，剪贴板保持原样。",path);
                        group.Add(path);
                    }
                    data.SetFileDropList(group);
                    using (var effect = new MemoryStream(BitConverter.GetBytes(1),false)) // DROPEFFECT_COPY, never MOVE
                    {
                        data.SetData("Preferred DropEffect",false,effect);
                        Clipboard.SetDataObject(data,true,4,35);
                    }
                }
            }
            return nonce;
        }
    }
}
