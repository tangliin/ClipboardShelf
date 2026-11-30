using System;
using System.IO;

namespace ClipboardShelf
{
    internal static class StoreCheck
    {
        private static void Check(bool condition, string message)
        {
            if (!condition) throw new Exception("StoreCheck: " + message);
        }

        public static void Main()
        {
            string root = Path.Combine(Path.GetTempPath(), "ClipboardShelfTest-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            try
            {
                CheckHistory(root);
                CheckSearchOrder(Path.Combine(root, "search-order"));
                CheckResultRows();
                Console.WriteLine("StoreCheck passed: persistence, deduplication, multi-term search, pin order, filters, expiry, failed writes and corruption.");
            }
            finally { Directory.Delete(root, true); }
        }

        private static string[] Marked(string text, System.Collections.Generic.List<MatchSpan> hits)
        {
            return hits.ConvertAll(hit => text.Substring(hit.Start, hit.Length)).ToArray();
        }

        private static void CheckResultRows()
        {
            string original = new string('前', 15000) + "🙂abcdefghijk计划\r\n交付给Été。";
            ResultRow row = new ResultSearch("项目　计划 été 交付").Row(original, "项目🔖");
            Check(row.Title == "项目🔖" && String.Join("|", Marked(row.Title, row.TitleMatches)) == "项目", "favorite alias title");
            Check(row.Snippet.StartsWith("…🙂") && !row.Snippet.Contains("\n"), "distant matching single-line snippet");
            Check(String.Join("|", Marked(row.Snippet, row.SnippetMatches)) == "计划|交付|Été", "Unicode offsets after multiline normalization");
            row = new ResultSearch("").Row("\r\n　目录\n \n 第二行", "");
            Check(row.Title == "目录" && row.Snippet == "第二行", "first meaningful line and continuation");
            row = new ResultSearch("ab ABC").Row("🙂aBc!", "");
            Check(row.Snippet == "" && String.Join("|", Marked(row.Title, row.TitleMatches)) == "aBc", "overlapping terms merged");
            Check(new ResultSearch("").Row("\r\n\t", "").Title == "空白文本", "whitespace-only clip");
            row = new ResultSearch("入口").Row("https://example.org", new string('名', 150) + "入口");
            Check(row.Title.StartsWith("…") && String.Join("|", Marked(row.Title, row.TitleMatches)) == "入口"
                && row.Snippet == "https://example.org" && row.SnippetMatches.Count == 0, "distant hit in alias only");
            string word = new string('研', 150);
            row = new ResultSearch(word).Row(new string('前', 300) + word, "");
            Check(row.Snippet.StartsWith("…") && row.Snippet.EndsWith("…") && row.SnippetMatches.Count == 1
                && Marked(row.Snippet, row.SnippetMatches)[0].StartsWith("研研"), "visible portion of long term");
            row = new ResultSearch("").Row(new string('a', 51) + "👩‍💻接续", "");
            Check(row.Title.Contains("👩‍💻") && row.Snippet == "接续", "joined emoji stays intact");
            foreach (char glyph in new char[] { '例', 'x' })
            {
                string line = new string(glyph, 40) + "目标WORD";
                var terms = new ResultSearch("word");
                row = terms.Row(line, "");
                Check(row.Title == line && row.SnippetMatches[0].Start <= 13
                    && Marked(row.Snippet, row.SnippetMatches)[0] == "WORD", "late title hit visible in narrow excerpt");
                row = terms.Row("https://example.org", line);
                Check(row.TitleMatches[0].Start <= 13 && Marked(row.Title, row.TitleMatches)[0] == "WORD",
                      "late favorite name hit visible in narrow title");
            }
        }

        private static void CheckSearchOrder(string root)
        {
            DateTime now = new DateTime(2026, 2, 10, 12, 0, 0, DateTimeKind.Utc);
            var store = new HistoryStore(root, delegate { return now; });
            store.Add("收藏原文\r\nFirst  原样");
            Clip first = store.Search("first", null, null, false, 0)[0];
            store.SetFavorite(first.Id, true, "甲 备忘");
            now = now.AddMinutes(1);
            store.Add("最早的普通记录");
            now = now.AddMinutes(1);
            store.Add("第二条收藏");
            Clip second = store.Search("第二", null, null, false, 0)[0];
            store.SetFavorite(second.Id, true, "乙");
            now = now.AddMinutes(1);
            store.Add("较新的普通记录");
            var rows = store.Search(" \t ", null, null, false, 0);
            Check(rows.Count == 4 && rows[0].Id == second.Id && rows[1].Id == first.Id
                && rows[2].Text == "较新的普通记录" && rows[3].Text == "最早的普通记录", "favorite group first; newest first in each group");
            var matches = store.Search("备忘　 fiRST\t原文", null, null, false, 0);
            Check(matches.Count == 1 && matches[0].Id == first.Id && matches[0].Text == "收藏原文\r\nFirst  原样",
                  "each Unicode-whitespace-separated term can match the name or original text");
            Check(store.Search("备忘 不存在", null, null, false, 0).Count == 0, "all terms are required");
            now = now.AddDays(31);
            store.Add("今天");
            store.Prune();
            rows = store.Search("", null, null, false, 0);
            Check(rows.Count == 3 && rows[0].Id == second.Id && rows[1].Id == first.Id
                && rows[2].Text == "今天", "pruning still follows dates across both groups");
        }

        private static void CheckHistory(string root)
        {
            DateTime now = new DateTime(2026, 1, 1, 8, 0, 0, DateTimeKind.Utc);
            Func<DateTime> clock = delegate { return now; };
            var store = new HistoryStore(root, clock);
            Check(store.RetentionDays == 30, "default retention");

            const string sample = "资料😀\r\n附录：SAMPLE%_[]\0\uD800";
            store.Add(sample);
            Clip first = store.Search("sample%_[]", null, null, false, 1)[0];
            store.SetFavorite(first.Id, true, "  指南  ");
            now = now.AddMinutes(1);
            store.Add("过期的普通记录");
            now = now.AddDays(1);
            store.Add("https://example.org/notes");
            DateTime edge = now;
            now = now.AddMinutes(2);
            store.Add("请打开 https://example.org/notes 阅读");
            now = now.AddHours(2);
            store.Add(sample);
            Check(store.Search(null, null, null, false, 0).Count == 4, "exact text deduplication");
            Clip recent = store.Search("", null, null, false, 0)[0];
            Check(recent.Id == first.Id && recent.Favorite && recent.Name == "指南" && recent.CopiedUtc == now,
                  "recopy keeps identity, updates time, preserves favorite and alias");
            var matches = store.Search("example.org", null, null, false, 2);
            Check(matches.Count == 1 && matches[0].IsLink, "whole URL classification");
            Check(store.Search("example.org", null, null, false, 1).Count == 1, "text containing a URL");
            Check(store.Search("*", null, null, false, 0).Count == 0, "literal search");
            var inRange = store.Search("", edge.ToLocalTime(), edge.AddMinutes(2).ToLocalTime(), false, 0);
            Check(inRange.Count == 1 && inRange[0].Text == "https://example.org/notes", "local bounds [start,end)");

            now = edge.AddDays(30);
            // A left-over staging file is not a committed item, even if it contains partial data.
            string pending = Path.Combine(root, "pending-" + Guid.NewGuid().ToString("N") + ".tmp");
            File.WriteAllText(pending, "partial");
            store = new HistoryStore(root, clock);
            Check(!File.Exists(pending), "recover interrupted write");
            Check(store.Search("", null, null, false, 0).Count == 3, "older purged, exact cutoff retained");
            recent = store.Search("指南", null, null, true, 0)[0];
            Check(recent.Text == sample && recent.Id == first.Id, "Unicode, NUL, line breaks and alias round-trip");

            store.SetRetentionDays(1);
            store = new HistoryStore(root, clock);
            Check(store.RetentionDays == 1 && store.Search("", null, null, false, 0).Count == 1,
                  "changed retention persisted, expired favorite preserved");
            bool rejected = false;
            try { store.SetRetentionDays(0); }
            catch (ArgumentOutOfRangeException) { rejected = true; }
            Check(rejected && store.RetentionDays == 1, "reject invalid retention");
            store.SetFavorite(first.Id, false, "");
            Check(store.Search("", null, null, false, 0).Count == 0, "expired unfavorited item removed");

            store.Add("保留一份，用于损坏检测");
            Clip survivor = store.Search("", null, null, false, 0)[0];
            store.Add("待删除");
            store.Delete(store.Search("待删除", null, null, false, 0)[0].Id);
            Check(new HistoryStore(root, clock).Search("", null, null, false, 0).Count == 1, "durable delete");

            string path = Path.Combine(root, survivor.Id.ToString("N") + ".clip");
            byte[] broken = File.ReadAllBytes(path);
            broken[broken.Length / 2] ^= 0x40;
            File.WriteAllBytes(path, broken);
            bool reported = false;
            try { new HistoryStore(root, clock); }
            catch (InvalidDataException e) { reported = e.Message.Contains(Path.GetFileName(path)); }
            Check(reported && File.Exists(path) && File.ReadAllBytes(path)[broken.Length / 2] == broken[broken.Length / 2],
                  "corruption reported without overwriting evidence");

            // Force a filesystem error without depending on Windows sharing or administrator privileges.
            string isolated = Path.Combine(root, "cannot-replace");
            var failing = new HistoryStore(isolated, clock);
            Directory.CreateDirectory(Path.Combine(isolated, "retention.dat"));
            bool failed = false;
            try { failing.SetRetentionDays(45); }
            catch (IOException) { failed = true; }
            catch (UnauthorizedAccessException) { failed = true; }
            Check(failed && failing.RetentionDays == 30, "failed commit did not update memory");
        }
    }
}
