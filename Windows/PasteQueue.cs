using System;
using System.Collections.Generic;

namespace ClipboardShelf
{
    // A session retains only history IDs. Repeated copies intentionally occupy separate positions.
    internal sealed class PasteQueue
    {
        private readonly List<Guid> ids = new List<Guid>();
        private int next;
        private bool busy;
        private uint boundary;
        internal event Action Changed;
        internal bool Collecting { get; private set; }
        internal bool Ready { get { return !Collecting && next < ids.Count; } }
        internal bool Failed { get; private set; }
        internal int Total { get { return ids.Count; } }
        internal int Taken { get { return next; } }
        internal string Hint { get; set; }

        internal void Start(uint sequence)
        {
            if (busy || Ready || Collecting) return;
            ids.Clear();
            next = 0;
            Failed = false;
            Hint = null;
            boundary = sequence;
            Collecting = true;
            Notify();
        }

        internal void Record(Clip clip, uint sequence)
        {
            if (!Collecting || clip == null || sequence == boundary) return;
            boundary = sequence;
            ids.Add(clip.Id);
            Notify();
        }

        internal void Finish()
        {
            if (!Collecting || ids.Count == 0) return;
            Collecting = false;
            Notify();
        }

        internal bool Take(Action<Guid> write)
        {
            if (!Ready || busy) return false;
            busy = true;
            try
            {
                write(ids[next]);
                ++next;
                Failed = false;
                return true;
            }
            catch { Failed = true; throw; }
            finally { busy = false; Notify(); }
        }

        internal void Skip()
        {
            if (!Ready || !Failed || busy) return;
            ++next;
            Failed = false;
            Notify();
        }

        internal void Cancel()
        {
            if (busy) return;
            ids.Clear();
            next = 0;
            Collecting = Failed = false;
            Hint = null;
            Notify();
        }

        private void Notify() { if (Changed != null) Changed(); }

        internal string Progress
        {
            get
            {
                if (Collecting) return "收集中 · " + Total + " 条";
                if (Ready) return "待取第 " + (Taken + 1) + " / " + Total + " 条" + (Failed ? " · 可重试或跳过" : "");
                return Total > 0 ? "连续粘贴已完成 · " + Total + " 条" : "";
            }
        }
    }
}
