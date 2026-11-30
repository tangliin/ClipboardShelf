using System;
using System.Collections.Generic;
using System.IO;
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
        public bool IsLink { get; private set; }

        internal Clip(Guid id, string text, DateTime copiedUtc, bool favorite, string name)
        {
            Id = id;
            Text = text;
            CopiedUtc = copiedUtc;
            Favorite = favorite;
            Name = name;
            IsLink = IsWebAddress(text);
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
        private const int PreferencesFormat = 0x31534350; // PCS1
        private const int DigestSize = 32;
        private readonly string directory;
        private readonly string preferencesPath;
        private readonly Func<DateTime> utcNow;
        private readonly Dictionary<Guid, Clip> byId = new Dictionary<Guid, Clip>();
        private readonly Dictionary<string, Clip> byText = new Dictionary<string, Clip>(StringComparer.Ordinal);
        private readonly SortedSet<Clip> newestFirst = new SortedSet<Clip>(new RecentFirstComparer());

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

        public void Add(string text)
        {
            if (String.IsNullOrEmpty(text)) return;
            Clip old;
            byText.TryGetValue(text, out old);
            Save(new Clip(old == null ? Guid.NewGuid() : old.Id, text, utcNow(),
                          old != null && old.Favorite, old == null ? "" : old.Name), old);
        }

        public void SetFavorite(Guid id, bool favorite, string name)
        {
            Clip old;
            if (!byId.TryGetValue(id, out old)) return;
            name = favorite ? (name ?? "").Trim() : "";
            if (!favorite && old.CopiedUtc < Cutoff()) { Delete(id); return; }
            if (old.Favorite == favorite && old.Name == name) return;
            Save(new Clip(id, old.Text, old.CopiedUtc, favorite, name), old);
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
            File.Delete(ClipPath(id));
            Unindex(clip);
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
        }

        public List<Clip> Search(string query, DateTime? fromLocal, DateTime? untilLocal, bool favoritesOnly, int kind)
        {
            DateTime from = fromLocal.HasValue ? fromLocal.Value.ToUniversalTime() : DateTime.MinValue;
            DateTime until = untilLocal.HasValue ? untilLocal.Value.ToUniversalTime() : DateTime.MaxValue;
            DateTime cutoff = Cutoff();
            string[] terms = (query ?? "").Split((char[])null, StringSplitOptions.RemoveEmptyEntries);
            var favorites = new List<Clip>();
            var ordinary = new List<Clip>();
            foreach (Clip clip in newestFirst)
            {
                if (clip.CopiedUtc < from) break;
                if (clip.CopiedUtc >= until || (!clip.Favorite && (favoritesOnly || clip.CopiedUtc < cutoff))) continue;
                if ((kind == 1 && clip.IsLink) || (kind == 2 && !clip.IsLink)) continue;
                if (!MatchesAll(clip, terms)) continue;
                (clip.Favorite ? favorites : ordinary).Add(clip);
            }
            favorites.AddRange(ordinary);
            return favorites;
        }

        private static bool MatchesAll(Clip clip, string[] terms)
        {
            foreach (string term in terms)
                if (clip.Text.IndexOf(term, StringComparison.OrdinalIgnoreCase) < 0
                 && clip.Name.IndexOf(term, StringComparison.OrdinalIgnoreCase) < 0) return false;
            return true;
        }

        private DateTime Cutoff() { return utcNow().AddDays(-RetentionDays); }
        private string ClipPath(Guid id) { return Path.Combine(directory, id.ToString("N") + ".clip"); }

        private sealed class RecentFirstComparer : IComparer<Clip>
        {
            public int Compare(Clip a, Clip b)
            {
                int order = b.CopiedUtc.CompareTo(a.CopiedUtc);
                return order == 0 ? a.Id.CompareTo(b.Id) : order;
            }
        }

        private void Index(Clip clip)
        {
            byId.Add(clip.Id, clip);
            byText.Add(clip.Text, clip);
            newestFirst.Add(clip);
        }

        private void Unindex(Clip clip)
        {
            byId.Remove(clip.Id);
            byText.Remove(clip.Text);
            newestFirst.Remove(clip);
        }

        private void Save(Clip clip, Clip old)
        {
            WriteFile(ClipPath(clip.Id), ClipFormat, delegate(BinaryWriter writer)
            {
                writer.Write(clip.CopiedUtc.Ticks);
                writer.Write(clip.Favorite);
                WriteText(writer, clip.Name);
                WriteText(writer, clip.Text);
            });
            if (old != null) Unindex(old);
            Index(clip);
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
