using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Automation;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal sealed class PasteTarget
    {
        internal IntPtr Window, Focus;
        internal uint Process;
        internal int[] Element;
    }

    internal interface IPasteDesktop
    {
        IntPtr Front { get; }
        uint Sequence { get; }
        bool OwnWindow(IntPtr window);
        PasteTarget Capture(IntPtr window, bool editable);
        bool Restore(PasteTarget target);
        bool ModifiersReleased();
        bool SameField(PasteTarget target);
        bool SameNativeFocus(PasteTarget target);
        bool Deliver(PasteTarget target, uint sequence);
    }

    internal sealed class AutoPaste : IDisposable
    {
        private readonly IPasteDesktop desktop;
        private readonly Func<long> now;
        private readonly Action<Action> later;
        private readonly WindowsPasteDesktop windows;
        private PasteTarget target;
        private Action<string> notice;
        private long generation;
        private uint capturedAt;
        internal long Session { get { return generation; } }

        internal AutoPaste()
        {
            windows = new WindowsPasteDesktop();
            desktop = windows;
            var clock = Stopwatch.StartNew();
            now = delegate { return clock.ElapsedMilliseconds; };
            later = delegate(Action action)
            {
                var timer = new System.Windows.Forms.Timer { Interval = 30 };
                timer.Tick += delegate { timer.Dispose(); action(); };
                timer.Start();
            };
        }

        internal AutoPaste(IPasteDesktop desktop, Func<long> now, Action<Action> later)
        {
            this.desktop = desktop;
            this.now = now;
            this.later = later;
        }

        internal void Capture(bool enabled)
        {
            Cancel();
            long token = generation;
            capturedAt = unchecked((uint)Environment.TickCount);
            bool canTrack = !enabled || windows == null || windows.Observe(WindowChanged);
            var front = desktop.Front;
            if (front == IntPtr.Zero || desktop.OwnWindow(front)) return;
            var found = desktop.Capture(front, enabled && canTrack);
            if (token == generation && desktop.Front == front) target = found;
        }

        internal void WindowChanged(IntPtr window, uint eventTime)
        {
            if (unchecked((int)(eventTime - capturedAt)) < 0 || target == null ||
                window == target.Window || desktop.OwnWindow(window)) return;
            Finish("已复制。窗口已切换，可在需要的位置按 Ctrl+V。");
        }

        internal void Cancel()
        {
            ++generation;
            target = null;
            notice = null;
            if (windows != null) windows.StopObserving();
        }

        private void Finish(string message)
        {
            var callback = notice;
            Cancel();
            if (callback != null && message != null) callback(message);
        }

        internal void Dismiss()
        {
            var origin = target;
            Cancel();
            if (origin != null && desktop.OwnWindow(desktop.Front)) desktop.Restore(origin);
        }

        internal void BeginCopy()
        {
            ++generation;
            notice = null;
        }

        internal void AfterCopy(bool enabled, uint sequence, Action<string> onNotice)
        {
            long token = ++generation;
            notice = onNotice;
            const string manual = "已复制，可按 Ctrl+V 粘贴。";
            if (target == null) { Finish(manual); return; }
            IntPtr front = desktop.Front;
            if (desktop.OwnWindow(front))
            {
                bool restored = desktop.Restore(target);
                if (token != generation) return;
                if (!restored) { Finish(manual); return; }
            }
            else if (front != target.Window) { Finish(manual); return; }
            if (token != generation) return;
            if (!enabled || sequence == 0 || target.Element == null) { Finish(manual); return; }
            TryPaste(token, sequence, now() + 650);
        }

        private void TryPaste(long token, uint sequence, long deadline)
        {
            if (token != generation || target == null) return;
            var origin = target;
            const string manual = "已复制。未能确认原输入框，可按 Ctrl+V 粘贴。";
            if (now() >= deadline || desktop.Sequence != sequence) { Finish(manual); return; }
            IntPtr front = desktop.Front;
            if (front != origin.Window && !desktop.OwnWindow(front)) { Finish(manual); return; }
            if (front != origin.Window || !desktop.ModifiersReleased())
            {
                later(delegate { TryPaste(token, sequence, deadline); });
                return;
            }
            bool matches = desktop.SameNativeFocus(origin) && desktop.SameField(origin);
            if (token != generation) return;
            if (!matches || now() >= deadline || desktop.Front != origin.Window ||
                !desktop.SameNativeFocus(origin) || !desktop.ModifiersReleased() || desktop.Sequence != sequence)
            { Finish(manual); return; }
            // Never retry a delivery, even if a target times out after handling WM_PASTE.
            string result = desktop.Deliver(origin, sequence) ? null : "已复制。原窗口未确认粘贴，请先检查输入框。";
            if (token == generation) Finish(result);
        }

        public void Dispose() { Cancel(); }
    }

    internal sealed class WindowsPasteDesktop : IPasteDesktop
    {
        public IntPtr Front { get { return Native.GetForegroundWindow(); } }
        public uint Sequence { get { return Native.GetClipboardSequenceNumber(); } }
        private IntPtr hook;
        private WinEventCallback callback;
        private static int inspecting;

        internal bool Observe(Action<IntPtr, uint> changed)
        {
            callback = delegate(IntPtr handle, uint eventId, IntPtr window, int obj, int child, uint thread, uint time)
            {
                if (handle == hook) changed(window, time);
            };
            hook = SetWinEventHook(3, 3, IntPtr.Zero, callback, 0, 0, 0); // EVENT_SYSTEM_FOREGROUND, OUTOFCONTEXT
            return hook != IntPtr.Zero;
        }

        internal void StopObserving()
        {
            if (hook != IntPtr.Zero) UnhookWinEvent(hook);
            hook = IntPtr.Zero;
            callback = null;
        }

        private static uint ProcessOf(IntPtr window)
        {
            uint pid;
            Native.GetWindowThreadProcessId(window, out pid);
            return pid;
        }

        public bool OwnWindow(IntPtr window) { return window != IntPtr.Zero && ProcessOf(window) == Native.GetCurrentProcessId(); }

        public PasteTarget Capture(IntPtr window, bool editable)
        {
            if (Native.IsTaskbar(window) || !Native.IsWindow(window)) return null;
            var target = new PasteTarget { Window = window, Process = ProcessOf(window) };
            if (editable)
            {
                target.Focus = FocusOf(window);
                if (target.Focus != IntPtr.Zero && SameNativeFocus(target)) target.Element = Inspect(target);
            }
            return target;
        }

        public bool Restore(PasteTarget target)
        {
            return Native.IsWindow(target.Window) && ProcessOf(target.Window) == target.Process &&
                   Native.SetForegroundWindow(target.Window);
        }

        public bool SameNativeFocus(PasteTarget target)
        {
            return target.Focus != IntPtr.Zero && ProcessOf(target.Window) == target.Process &&
                FocusOf(target.Window) == target.Focus && ProcessOf(target.Focus) == target.Process &&
                GetAncestor(target.Focus, 2) == target.Window;
        }

        private static IntPtr FocusOf(IntPtr window)
        {
            uint pid;
            uint thread = Native.GetWindowThreadProcessId(window, out pid);
            var info = new GuiThreadInfo { Size = Marshal.SizeOf(typeof(GuiThreadInfo)) };
            return thread != 0 && GetGUIThreadInfo(thread, ref info) ? info.Focus : IntPtr.Zero;
        }

        public bool SameField(PasteTarget target)
        {
            var current = Inspect(target);
            if (current == null || target.Element == null || current.Length != target.Element.Length) return false;
            for (int i = 0; i < current.Length; ++i) if (current[i] != target.Element[i]) return false;
            return true;
        }

        private static int[] Inspect(PasteTarget target)
        {
            // UIA providers can hang. Run on an MTA worker, cap the UI wait and never pile up workers.
            if (Interlocked.CompareExchange(ref inspecting, 1, 0) != 0) return null;
            var worker = Task.Factory.StartNew(delegate
            {
                try { return EditableIdentity(target); }
                catch (Exception) { return null; } // Provider lost focus, exited, denied access, etc.
                finally { Interlocked.Exchange(ref inspecting, 0); }
            }, CancellationToken.None, TaskCreationOptions.None, TaskScheduler.Default);
            return worker.Wait(140) ? worker.Result : null;
        }

        private static int[] EditableIdentity(PasteTarget target)
        {
            var field = AutomationElement.FocusedElement;
            if (field == null || field.Current.ProcessId != (int)target.Process ||
                !BooleanProperty(field, AutomationElement.IsPasswordProperty, false) ||
                !BooleanProperty(field, AutomationElement.IsEnabledProperty, true) ||
                !BooleanProperty(field, AutomationElement.HasKeyboardFocusProperty, true)) return null;
            var type = field.Current.ControlType;
            if (type != ControlType.Edit && type != ControlType.Document) return null;
            // Native HWND (when supplied by the provider) must belong to the same focused window.
            int hwndValue = field.Current.NativeWindowHandle;
            if (hwndValue != 0 && new IntPtr(hwndValue) != target.Focus) return null;
            object pattern;
            if (field.TryGetCurrentPattern(ValuePattern.Pattern, out pattern))
            {
                if (((ValuePattern)pattern).Current.IsReadOnly) return null;
            }
            else if (field.TryGetCurrentPattern(TextPattern.Pattern, out pattern))
            {
                // Only query a read-only attribute. No GetText(), Value or selection content is read.
                object readOnly = ((TextPattern)pattern).DocumentRange.GetAttributeValue(TextPattern.IsReadOnlyAttribute);
                if (!(readOnly is bool) || (bool)readOnly) return null;
            }
            else return null;
            if (NativeEditor(target.Focus) && (GetWindowLong(target.Focus, -16) & (0x20 | 0x800)) != 0) return null;
            var id = field.GetRuntimeId();
            return id != null && id.Length > 0 ? id : null;
        }

        private static bool BooleanProperty(AutomationElement field, AutomationProperty property, bool expected)
        {
            object value = field.GetCurrentPropertyValue(property, true);
            return value is bool && (bool)value == expected;
        }

        private static bool NativeEditor(IntPtr window)
        {
            var name = new StringBuilder(128);
            if (RealGetWindowClass(window, name, (uint)name.Capacity) == 0) return false;
            string cls = name.ToString().ToUpperInvariant();
            return cls == "EDIT" || cls == "RICHEDIT" || cls == "RICHEDIT20A" || cls == "RICHEDIT20W" ||
                   cls == "RICHEDIT50W" || cls == "RICHEDITD2D" || cls == "RICHEDITD2DPT";
        }

        public bool ModifiersReleased()
        {
            foreach (int key in new int[] { 0x10, 0x11, 0x12, 0x5B, 0x5C, 0x56 })
                if ((GetAsyncKeyState(key) & 0x8000) != 0) return false;
            return true;
        }

        public bool Deliver(PasteTarget target, uint sequence)
        {
            if (NativeEditor(target.Focus))
            {
                if (Front != target.Window || !SameNativeFocus(target) || !ModifiersReleased() || Sequence != sequence ||
                    (GetWindowLong(target.Focus, -16) & (0x20 | 0x800)) != 0) return false;
                UIntPtr result;
                return SendMessageTimeout(target.Focus, 0x0302, IntPtr.Zero, IntPtr.Zero, 0x23, 150, out result) != IntPtr.Zero;
            }
            // SendInput has no HWND target. Recheck after constructing the batch, then send once.
            var keys = new Input[] { Key(0x11, false), Key(0x56, false), Key(0x56, true), Key(0x11, true) };
            if (Front != target.Window || !SameNativeFocus(target) || !ModifiersReleased() || Sequence != sequence) return false;
            int size = Marshal.SizeOf(typeof(Input));
            uint sent = SendInput((uint)keys.Length, keys, size);
            // If Windows only accepted a prefix, release any synthetic keys left down by that prefix.
            if (sent == 2) SendInput(2, new Input[] { keys[2], keys[3] }, size);
            else if (sent == 1 || sent == 3) SendInput(1, new Input[] { keys[3] }, size);
            return sent == keys.Length;
        }

        private static Input Key(ushort key, bool up)
        {
            return new Input { Type = 1, Data = new InputData { Keyboard = new KeyboardInput { Key = key, Flags = up ? 2u : 0u } } };
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct GuiThreadInfo
        {
            public int Size, Flags;
            public IntPtr Active, Focus, Capture, MenuOwner, MoveSize, Caret;
            public int Left, Top, Right, Bottom;
        }
        [StructLayout(LayoutKind.Sequential)] private struct KeyboardInput { public ushort Key, Scan; public uint Flags, Time; public UIntPtr Extra; }
        [StructLayout(LayoutKind.Sequential)] private struct MouseInput { public int X,Y; public uint Data,Flags,Time; public UIntPtr Extra; }
        [StructLayout(LayoutKind.Explicit)] private struct InputData
        {
            [FieldOffset(0)] public KeyboardInput Keyboard;
            [FieldOffset(0)] public MouseInput Mouse;
        }
        [StructLayout(LayoutKind.Sequential)] private struct Input { public uint Type; public InputData Data; }
        private delegate void WinEventCallback(IntPtr hook, uint evt, IntPtr window, int obj, int child, uint thread, uint time);
        [DllImport("user32.dll")] private static extern IntPtr SetWinEventHook(uint min, uint max, IntPtr module, WinEventCallback proc, uint pid, uint tid, uint flags);
        [DllImport("user32.dll")] private static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll")] private static extern bool GetGUIThreadInfo(uint thread, ref GuiThreadInfo info);
        [DllImport("user32.dll")] private static extern IntPtr GetAncestor(IntPtr window, uint flag);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern uint RealGetWindowClass(IntPtr window, StringBuilder name, uint length);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowLong(IntPtr window, int index);
        [DllImport("user32.dll")] private static extern short GetAsyncKeyState(int key);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr SendMessageTimeout(IntPtr window, uint msg, IntPtr wp, IntPtr lp, uint flags, uint timeout, out UIntPtr result);
        [DllImport("user32.dll")] private static extern uint SendInput(uint count, Input[] inputs, int size);
    }
}
