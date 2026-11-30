using System;
using System.Collections.Generic;

namespace ClipboardShelf
{
    // Tests the same coordinator the tray uses, with imaginary windows and no OS input or clipboard.
    internal static class AutoPasteCheck
    {
        private sealed class Fake : IPasteDesktop
        {
            internal readonly IntPtr Own = new IntPtr(7), Source = new IntPtr(42), Other = new IntPtr(99);
            public IntPtr Front { get; set; }
            public uint Sequence { get; set; }
            internal bool Editable = true, FieldMatches = true, NativeMatches = true, Released = true, Sent = true;
            internal int Sends, Restores;
            internal long Time;
            internal Action DuringCheck;
            internal readonly Queue<Action> Queue = new Queue<Action>();
            internal readonly List<string> Notices = new List<string>();
            internal readonly AutoPaste Paste;

            internal Fake(bool enabled, bool editable)
            {
                Editable = editable;
                Front = Source;
                Sequence = 35;
                Paste = new AutoPaste(this, delegate { return Time; }, Queue.Enqueue);
                Paste.Capture(enabled);
                Front = Own;
            }
            public bool OwnWindow(IntPtr w) { return w == Own; }
            public PasteTarget Capture(IntPtr w, bool editable)
            {
                return new PasteTarget { Window = w, Process = 3, Focus = new IntPtr(48),
                    Element = editable && Editable ? new int[] { 12,13 } : null };
            }
            public bool Restore(PasteTarget t) { Restores++; return true; }
            public bool SameNativeFocus(PasteTarget t) { return NativeMatches; }
            public bool SameField(PasteTarget t)
            {
                if (DuringCheck != null) DuringCheck();
                return FieldMatches;
            }
            public bool ModifiersReleased() { return Released; }
            public bool Deliver(PasteTarget t, uint sequence)
            {
                Need(t.Window == Front && Sequence == sequence, "wrong destination or revision");
                Sends++;
                return Sent;
            }
            internal void Choose(bool enabled = true, uint sequence = 35)
            {
                Paste.BeginCopy();
                Paste.AfterCopy(enabled, sequence, Notices.Add);
            }
            internal void Tick()
            {
                Time += 35;
                if (Queue.Count != 0) Queue.Dequeue()();
            }
        }

        private static void Need(bool value, string message) { if (!value) throw new Exception(message); }

        public static int Main()
        {
            var ok = new Fake(true, true);
            ok.Choose();
            Need(ok.Restores == 1 && ok.Sends == 0, "bounded focus restoration");
            var stale = ok.Queue.Peek();
            ok.Front = ok.Source;
            ok.Released = false;
            ok.Tick();
            Need(ok.Sends == 0, "wait for modifiers");
            ok.Released = true;
            ok.Tick();
            stale();
            Need(ok.Sends == 1 && ok.Notices.Count == 0, "one delivery");

            foreach (string reason in new string[] { "revised", "thirdWindow", "changedRuntimeId", "changedNativeFocus",
                    "deadline", "modifiersHeld", "unknownSequence", "noEditableFocus", "disabled", "uncertainDelivery",
                    "revisionDuringUIA", "windowDuringUIA", "cancelDuringUIA", "cancel", "reopen", "switchedAwayAndBack" })
            {
                var f = new Fake(reason != "disabled", reason != "noEditableFocus");
                f.Choose(reason != "disabled", reason == "unknownSequence" ? 0u : 35u);
                f.Front = f.Source;
                switch (reason)
                {
                    case "revised": f.Sequence++; break;
                    case "thirdWindow": f.Front = f.Other; break;
                    case "changedRuntimeId": f.FieldMatches = false; break;
                    case "changedNativeFocus": f.NativeMatches = false; break;
                    case "deadline": f.Time += 700; break;
                    case "modifiersHeld": f.Released = false; break;
                    case "uncertainDelivery": f.Sent = false; break;
                    case "revisionDuringUIA": f.DuringCheck = delegate { f.Sequence++; }; break;
                    case "windowDuringUIA": f.DuringCheck = delegate { f.Front = f.Other; }; break;
                    case "cancelDuringUIA": f.DuringCheck = delegate { f.Paste.Cancel(); }; break;
                    case "cancel": f.Paste.Cancel(); break;
                    case "reopen": f.Paste.Capture(true); break;
                    case "switchedAwayAndBack": f.Paste.WindowChanged(f.Other, unchecked((uint)Environment.TickCount)); break;
                }
                for (int i = 0; i < 24; i++) f.Tick();
                bool quiet = reason == "cancel" || reason == "reopen" || reason == "cancelDuringUIA";
                Need(f.Notices.Count == (quiet ? 0 : 1), "wrong notice: " + reason);
                Need(f.Sends == (reason == "uncertainDelivery" ? 1 : 0), "unexpected delivery: " + reason);
            }
            Console.WriteLine("Passed opt-in, foreground, UIA identity, revision, modifier, expiry, one-shot and cancellation cases.");
            return 0;
        }
    }
}
