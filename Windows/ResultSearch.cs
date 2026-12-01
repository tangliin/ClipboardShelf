using System;
using System.Collections.Generic;
using System.Globalization;

namespace ClipboardShelf
{
    internal struct MatchSpan
    {
        public int Start { get; private set; }
        public int Length { get; private set; }
        public int End { get { return Start + Length; } }
        internal MatchSpan(int start, int length) : this() { Start = start; Length = length; }
    }

    internal sealed class ResultRow
    {
        public string Title { get; private set; }
        public string Snippet { get; private set; }
        public List<MatchSpan> TitleMatches { get; private set; }
        public List<MatchSpan> SnippetMatches { get; private set; }
        internal ResultRow(string title, List<MatchSpan> titleHits, string snippet, List<MatchSpan> snippetHits)
        {
            Title = title; TitleMatches = titleHits; Snippet = snippet; SnippetMatches = snippetHits;
        }
    }

    internal sealed class ResultSearch
    {
        private readonly string[] words;
        private const StringComparison Comparison = StringComparison.OrdinalIgnoreCase;
        // Wide glyphs can be clipped well before the title's 52-unit storage budget.
        private const int ProminentStart = 16;
        public ResultSearch(string query)
        {
            words = (query ?? "").Split((char[])null, StringSplitOptions.RemoveEmptyEntries);
        }

        public bool Matches(string text, string alias, string imageText = null)
        {
            foreach (string word in words)
                if (text.IndexOf(word, Comparison) < 0 && alias.IndexOf(word, Comparison) < 0 &&
                    (imageText == null || imageText.IndexOf(word, Comparison) < 0)) return false;
            return true;
        }

        public ResultRow Row(string text, string alias)
        {
            bool named = !String.IsNullOrWhiteSpace(alias);
            string heading = named ? alias : text;
            int start = NextContent(heading, 0);
            if (start == heading.Length)
                return new ResultRow("空白文本", new List<MatchSpan>(), "", new List<MatchSpan>());

            MatchSpan? nameHit = named ? FirstHit(heading, words, start) : null;
            if (nameHit.HasValue && nameHit.Value.Start - start <= ProminentStart && nameHit.Value.End - start <= 52)
                nameHit = null;
            MatchSpan titleRange = Window(heading, start, nameHit, 52, !named);
            bool moreTitle = titleRange.End < heading.Length && !Char.IsWhiteSpace(heading[titleRange.End]);
            List<MatchSpan> titleHits;
            string title = Fragment(heading, titleRange, named && titleRange.Start > start, moreTitle, out titleHits);

            int next = NextContent(text, named ? 0 : titleRange.End);
            // Prefer words the title didn't already show. Matching can span the alias and the body.
            string shown = heading.Substring(titleRange.Start, titleRange.Length);
            string[] missing = Array.FindAll(words, delegate(string word) {
                int at = shown.IndexOf(word, Comparison);
                return at < 0 || at > ProminentStart;
            });
            MatchSpan? hit = FirstHit(text, missing, 0);
            if (!hit.HasValue && next < text.Length && missing.Length != words.Length) hit = FirstHit(text, words, next);
            if (!hit.HasValue && next == text.Length) return new ResultRow(title, titleHits, "", new List<MatchSpan>());
            int begin = hit.HasValue ? NextContent(text, 0) : next;
            MatchSpan bodyRange = Window(text, begin, hit, 106, false);
            List<MatchSpan> bodyHits;
            string snippet = Fragment(text, bodyRange, bodyRange.Start > begin, bodyRange.End < text.Length, out bodyHits);
            return new ResultRow(title, titleHits, snippet, bodyHits);
        }

        private static int NextContent(string source, int index)
        {
            while (index < source.Length && Char.IsWhiteSpace(source[index])) index++;
            return index;
        }

        private static MatchSpan? FirstHit(string source, string[] terms, int start)
        {
            MatchSpan? first = null;
            foreach (string word in terms)
            {
                int at = source.IndexOf(word, start, Comparison);
                if (at >= 0 && (!first.HasValue || at < first.Value.Start)) first = new MatchSpan(at, word.Length);
            }
            return first;
        }

        private static MatchSpan Window(string source, int start, MatchSpan? hit, int limit, bool firstLine)
        {
            int left = hit.HasValue ? Math.Max(start, hit.Value.Start - 12) : start;
            int end = left + Math.Min(limit, source.Length - left);
            if (firstLine)
            {
                for (int i = left; i < end; i++)
                    if ("\r\n\v\f\u0085\u2028\u2029".IndexOf(source[i]) >= 0) { end = i; break; }
            }
            while (left > 0 && InsideElement(source, left)) left--;
            while (end < source.Length && InsideElement(source, end)) end++;
            return new MatchSpan(left, end - left);
        }

        // .NET Framework predates modern emoji segmentation. Keep surrogate pairs, combining
        // marks, skin-tone modifiers and characters joined with a ZWJ together at excerpt edges.
        private static bool InsideElement(string text, int i)
        {
            char c = text[i];
            if (Char.IsLowSurrogate(c) && Char.IsHighSurrogate(text[i - 1])) return true;
            if (c == '\u200D' || text[i - 1] == '\u200D') return true;
            if (Char.IsSurrogatePair(text, i))
            {
                int point = Char.ConvertToUtf32(text, i);
                if (point >= 0x1F3FB && point <= 0x1F3FF) return true;
            }
            UnicodeCategory category = CharUnicodeInfo.GetUnicodeCategory(text, i);
            return category == UnicodeCategory.NonSpacingMark || category == UnicodeCategory.SpacingCombiningMark
                || category == UnicodeCategory.EnclosingMark;
        }

        private string Fragment(string source, MatchSpan window, bool leading, bool trailing, out List<MatchSpan> hits)
        {
            int start = NextContent(source, window.Start);
            int end = window.End;
            while (end > start && Char.IsWhiteSpace(source[end - 1])) end--;
            hits = new List<MatchSpan>();
            if (start >= end) return "";
            char[] display = source.ToCharArray(start, end - start);
            for (int i = 0; i < display.Length; i++)
                if (Char.IsWhiteSpace(display[i])) display[i] = ' ';
            bool[] marks = new bool[display.Length];
            foreach (string word in words)
            {
                int pos = Math.Max(0, start - word.Length + 1);
                int stop = end + Math.Min(source.Length - end, word.Length - 1);
                while (pos < stop)
                {
                    int at = source.IndexOf(word, pos, stop - pos, Comparison);
                    if (at < 0) break;
                    for (int i = Math.Max(start, at); i < Math.Min(end, at + word.Length); i++) marks[i - start] = true;
                    pos = at + word.Length;
                }
            }
            for (int i = 0; i < marks.Length;)
            {
                if (!marks[i]) { i++; continue; }
                int begin = i;
                while (i < marks.Length && marks[i]) i++;
                hits.Add(new MatchSpan(begin + (leading ? 1 : 0), i - begin));
            }
            return (leading ? "…" : "") + new string(display) + (trailing ? "…" : "");
        }
    }
}
