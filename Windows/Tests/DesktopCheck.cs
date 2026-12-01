using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Collections.Specialized;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace ClipboardShelf
{
    // This check replaces the real clipboard on a disposable CI runner. It must never run by
    // default on a developer's desktop. The target process exposes only synthetic test fields.
    internal static class DesktopCheck
    {
        private const string Sample = "ClipboardShelf 原生桌面验证 1.3";
        private const int Prepare = 0x8001, State = 0x8002, GrantForeground = 0x8003, Stop = 0x8004;
        private const int InspectImage = 0x8005, InspectFiles = 0x8006, HoldClipboard = 0x8007, ReleaseClipboard = 0x8008;
        private const int FirstFocused = 1, SecondFocused = 2, SecretFocused = 4, ExactPaste = 8, Empty = 16;
        private static volatile string stage = "startup";

        [STAThread]
        public static int Main(string[] args)
        {
            bool targetMode = args.Length == 3 && args[1] == "--target";
            if ((!targetMode && args.Length != 1) || args[0] != "--isolated-desktop" ||
                !String.Equals(Environment.GetEnvironmentVariable("GITHUB_ACTIONS"), "true", StringComparison.OrdinalIgnoreCase) ||
                Environment.GetEnvironmentVariable("RUNNER_ENVIRONMENT") != "github-hosted" || !Environment.UserInteractive)
            {
                Console.Error.WriteLine("DesktopCheck requires --isolated-desktop on an interactive, disposable GitHub-hosted runner.");
                return 2;
            }
            using (var watchdog = new System.Threading.Timer(delegate
            {
                Console.Error.WriteLine("DesktopCheck timed out during " + stage);
                Environment.Exit(2);
            }, null, TimeSpan.FromSeconds(45), Timeout.InfiniteTimeSpan))
            {
                try
                {
                    Application.EnableVisualStyles();
                    Application.SetCompatibleTextRenderingDefault(false);
                    if (targetMode)
                    {
                        using (var target = new TargetForm(UInt32.Parse(args[2], CultureInfo.InvariantCulture)))
                            Application.Run(target);
                    }
                    else Run();
                    return 0;
                }
                catch (Exception ex) { Console.Error.WriteLine("DesktopCheck failed during " + stage + ": " + ex); return 1; }
            }
        }

        private sealed class TargetForm : Form
        {
            private readonly TextBox[] fields = { new TextBox(), new TextBox(), new TextBox { UseSystemPasswordChar = true } };
            private readonly uint coordinator;

            internal TargetForm(uint coordinator)
            {
                this.coordinator = coordinator;
                Text = "ClipboardShelf synthetic input target";
                ClientSize = new Size(380, 140);
                for (int i = 0; i < fields.Length; ++i)
                {
                    fields[i].SetBounds(12, 12 + 38 * i, 340, 24);
                    Controls.Add(fields[i]);
                }
                Shown += delegate
                {
                    Console.Out.WriteLine(Handle.ToInt64().ToString(CultureInfo.InvariantCulture));
                    Console.Out.Flush();
                };
            }

            protected override void WndProc(ref Message m)
            {
                if (m.Msg == Prepare)
                {
                    int index = m.WParam.ToInt32();
                    Activate();
                    if (m.LParam == IntPtr.Zero) foreach (var f in fields) f.Clear();
                    fields[index].Focus();
                    m.Result = new IntPtr(1);
                }
                else if (m.Msg == State)
                {
                    int state = (fields[0].Focused ? FirstFocused : 0) | (fields[1].Focused ? SecondFocused : 0) |
                                (fields[2].Focused ? SecretFocused : 0);
                    if (fields[0].Text == Sample && fields[1].TextLength == 0 && fields[2].TextLength == 0) state |= ExactPaste;
                    if (fields[0].TextLength == 0 && fields[1].TextLength == 0 && fields[2].TextLength == 0) state |= Empty;
                    m.Result = new IntPtr(state);
                }
                else if (m.Msg == HoldClipboard) m.Result = Native.OpenClipboard(Handle) ? new IntPtr(1) : IntPtr.Zero;
                else if (m.Msg == ReleaseClipboard) m.Result = Native.CloseClipboard() ? new IntPtr(1) : IntPtr.Zero;
                else if (m.Msg == InspectImage)
                {
                    try
                    {
                        // This is a second process consuming standard clipboard formats, with no history store.
                        using (Image image = Clipboard.GetImage())
                        using (var png = Clipboard.GetData("PNG") as MemoryStream)
                        using (var bitmap = png == null ? null : new Bitmap(png))
                            m.Result = image != null && image.Width == 3 && image.Height == 2 && bitmap != null &&
                                bitmap.GetPixel(1,0).ToArgb() == Color.FromArgb(95,176,64,43).ToArgb() ? new IntPtr(1) : IntPtr.Zero;
                    }
                    catch (Exception) { m.Result = IntPtr.Zero; }
                }
                else if (m.Msg == InspectFiles)
                {
                    try
                    {
                        var files = Clipboard.GetFileDropList();
                        using (var effect = Clipboard.GetData("Preferred DropEffect") as MemoryStream)
                            m.Result = files.Count == 2 && Path.GetFileName(files[0]) == "先.txt" &&
                                Path.GetFileName(files[1]) == "后目录" && effect != null && effect.Length >= 4 &&
                                BitConverter.ToUInt32(effect.ToArray(),0) == 1 ? new IntPtr(1) : IntPtr.Zero;
                    }
                    catch (Exception) { m.Result = IntPtr.Zero; }
                }
                else if (m.Msg == GrantForeground) m.Result = AllowSetForegroundWindow(coordinator) ? new IntPtr(1) : IntPtr.Zero;
                else if (m.Msg == Stop) { BeginInvoke(new Action(Close)); m.Result = new IntPtr(1); }
                else base.WndProc(ref m);
            }
        }

        private static void Run()
        {
            string temp = Path.Combine(Path.GetTempPath(), "ClipboardShelf-Desktop-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(temp);
            try
            {
                var start = new ProcessStartInfo(Application.ExecutablePath,
                    "--isolated-desktop --target " + Native.GetCurrentProcessId().ToString(CultureInfo.InvariantCulture)) {
                    UseShellExecute = false, RedirectStandardOutput = true, CreateNoWindow = true
                };
                using (var child = Process.Start(start))
                using (var panel = new HistoryWindow(new HistoryStore(temp), delegate { }, delegate { }))
                {
                    IntPtr source = IntPtr.Zero;
                    try
                    {
                        stage = "starting second process";
                        var line = child.StandardOutput.ReadLineAsync();
                        Need(line.Wait(4000) && line.Result != null, "target did not publish a window handle");
                        source = new IntPtr(Int64.Parse(line.Result, CultureInfo.InvariantCulture));
                        uint pid;
                        Native.GetWindowThreadProcessId(source, out pid);
                        Need(pid == (uint)child.Id && pid != Native.GetCurrentProcessId(), "target belongs to the wrong process");
                        var owner = panel.Handle;

                        stage = "clipboard capture and privacy";
                        CheckClipboard(owner);
                        stage = "native image and full file group clipboard round trips";
                        CheckMediaClipboard(owner,source,temp);
                        stage = "default physical hotkey registration";
                        var key = Shortcut.Read(Path.Combine(temp, "no-saved-shortcut"));
                        uint mapped = Native.MapVirtualKey(0x29, 3);
                        Need(key.Modifiers == 2 && (uint)key.Key == (mapped == 0 ? 0xC0u : mapped), "default is not Ctrl + the key left of 1");
                        Need(Native.RegisterHotKey(owner, 57, key.Modifiers | 0x4000u, (uint)key.Key), "clean runner could not register the default hotkey");
                        Need(Native.UnregisterHotKey(owner, 57), "unregister default hotkey");

                        foreach (string mode in new string[] { "ordinary", "password", "changed field" })
                        {
                            stage = "focus source for " + mode;
                            int index = mode == "password" ? 2 : 0;
                            FocusSource(source, pid, index, true);
                            if (mode == "ordinary")
                            {
                                // Wait for the accessibility provider of the newly created test process to be ready.
                                var inspector = new WindowsPasteDesktop();
                                WaitFor(delegate
                                {
                                    var t = inspector.Capture(source, true);
                                    return t != null && t.Element != null;
                                }, "ordinary TextBox not reported as an editable UIA focus", 3500);
                            }
                            using (var paste = new AutoPaste())
                            {
                                paste.Capture(true);
                                ShowPanel(panel, source);
                                if (mode == "changed field")
                                {
                                    FocusSource(source, pid, 1, false);
                                    ShowPanel(panel, source);
                                }
                                stage = "paste decision for " + mode;
                                paste.BeginCopy();
                                uint revision = WriteMarked(owner);
                                string hint = null;
                                paste.AfterCopy(true, revision, delegate(string value) { hint = value; });
                                if (mode == "ordinary")
                                {
                                    WaitFor(delegate { return hint != null || (Call(source, State) & ExactPaste) != 0; },
                                        "ordinary TextBox received no paste", 2000);
                                    Need(hint == null && (Call(source, State) & ExactPaste) != 0, "ordinary field unexpectedly fell back: " + hint);
                                }
                                else
                                {
                                    WaitFor(delegate { return hint != null; }, "expected manual-paste fallback", 1700);
                                    Pump(750);
                                    Need((Call(source, State) & Empty) != 0, "fallback still wrote to a field");
                                    Need(Clipboard.GetText(TextDataFormat.UnicodeText) == Sample, "manual fallback lost the synthetic copy");
                                }
                                panel.Hide();
                            }
                        }
                        // Ordinary history takes exercise recency in copy mode, independently of the
                        // queue's enabled-auto-paste fixture and its target-field assertions.
                        using (var recencyTray = new TrayApp(Path.Combine(temp, "recency-tray")))
                            CheckRecentPanel(recencyTray, source, pid);
                        stage = "ordered manual paste through the production tray listener";
                        CheckQueueSession(Path.Combine(temp, "queue-tray"), source, pid);
                        Console.WriteLine("Passed Windows two-process clipboard capture, privacy markers, physical hotkey registration, native paste, password and changed-focus fallback.");
                    }
                    finally
                    {
                        try { if (source != IntPtr.Zero && !child.HasExited) Call(source, Stop); }
                        finally { if (!child.WaitForExit(1800)) { child.Kill(); child.WaitForExit(1000); } }
                    }
                }
            }
            finally { if (Directory.Exists(temp)) Directory.Delete(temp, true); }
        }

        private static T TrayField<T>(TrayApp tray, string field)
        {
            return (T)typeof(TrayApp).GetField(field, System.Reflection.BindingFlags.NonPublic |
                System.Reflection.BindingFlags.Instance).GetValue(tray);
        }

        private static void CheckQueueSession(string directory, IntPtr source, uint pid)
        {
            Directory.CreateDirectory(directory);
            File.WriteAllText(Path.Combine(directory, "auto-paste.enabled"), "1");
            Clipboard.SetText("before the synthetic queue");
            FocusSource(source, pid, 0, true);
            using (var tray = new TrayApp(directory))
            {
                var command = TrayField<ToolStripMenuItem>(tray, "queueCommand");
                var queue = TrayField<PasteQueue>(tray, "queue");
                var store = TrayField<HistoryStore>(tray, "store");
                var listener = TrayField<Listener>(tray, "window");
                Call(source, GrantForeground);
                CheckSettingsDialog(tray);
                FocusSource(source, pid, 0, true);
                command.PerformClick();
                Need(queue.Collecting && queue.Total == 0, "start requires future copies");
                Clipboard.SetText("第一段");
                WaitFor(delegate { return queue.Total == 1; }, "listener captures first revision", 2500);
                MediaClipboard.WriteText("合成 OCR 选中文字");
                WaitFor(delegate { return TrayField<uint>(tray, "lastSequence") == Native.GetClipboardSequenceNumber(); },
                    "listener checked marked OCR write", 2500);
                Need(queue.Total == 1 && store.Search("合成 OCR", null, null, false, 0).Count == 0,
                    "own OCR clipboard output is not collected or recorded");
                Clipboard.SetText("第一段");
                WaitFor(delegate { return queue.Total == 2; }, "a second external copy of the same text is included", 2500);
                Clipboard.SetText("final segment");
                WaitFor(delegate { return queue.Total == 3; }, "listener captures the last external revision", 2500);
                Clip beforeTake = store.Search("第一段", null, null, false, 0)[0];
                Need((Call(source, State) & Empty) != 0, "target field starts empty immediately before the queue take");
                command.PerformClick();
                Need(store.Search("", null, null, false, 0)[0].Id == beforeTake.Id &&
                    store.Find(beforeTake.Id).CopiedUtc > beforeTake.CopiedUtc, "taking a queued item updates exactly that history record");
                Need(queue.Ready && queue.Taken == 1 && Clipboard.GetText() == "第一段", "finish writes the first native item");
                Need((Call(source, State) & Empty) != 0, "queue does not auto-paste into the target with auto-paste enabled");

                // Confirm the failure path using the same Windows listener that receives WM_HOTKEY.
                Action next = delegate
                {
                    if (TrayField<bool>(tray, "queueKeyRegistered")) Call(listener.Handle, 0x0312, 3);
                    else command.PerformClick();
                };
                store.Delete(store.Search("第一段", null, null, false, 0)[0].Id);
                next();
                Need(queue.Failed && queue.Taken == 1 && Clipboard.GetText() == "第一段",
                    "a cleaned-up pending item neither advances nor clobbers the clipboard");
                TrayField<ToolStripMenuItem>(tray, "queueSkip").PerformClick();
                next();
                Need(!queue.Ready && queue.Taken == 3 && Clipboard.GetText() == "final segment" &&
                    !TrayField<bool>(tray, "queueKeyRegistered") && (Call(source, State) & Empty) != 0,
                    "skip and next finish in order, release the shortcut and leave the target untouched");
                var chord = TrayField<Shortcut>(tray, "shortcut");
                bool reserved = Native.RegisterHotKey(listener.Handle, 79, chord.Modifiers | 4u | 0x4000u, (uint)chord.Key);
                try
                {
                    command.PerformClick();
                    Clipboard.SetText("冲突回退一");
                    WaitFor(delegate { return queue.Total == 1; }, "new queue accepts first item", 2500);
                    Clipboard.SetText("冲突回退二");
                    WaitFor(delegate { return queue.Total == 2; }, "new queue accepts second item", 2500);
                    command.PerformClick();
                    Need(queue.Ready && !TrayField<bool>(tray, "queueKeyRegistered") && queue.Hint.Contains("托盘"),
                        "an occupied next shortcut leaves the tray and history actions available");
                    TrayField<ToolStripMenuItem>(tray, "queueCancel").PerformClick();
                    Need(queue.Total == 0 && !queue.Collecting && !queue.Ready, "tray cancellation clears pending native writes");
                }
                finally { if (reserved) Native.UnregisterHotKey(listener.Handle, 79); }
            }
        }

        private static void CheckRecentPanel(TrayApp tray, IntPtr source, uint pid)
        {
            stage = "latest native clipboard before hotkey and after prolonged clipboard lock";
            var history = TrayField<HistoryWindow>(tray, "history");
            var store = TrayField<HistoryStore>(tray, "store");
            var listener = TrayField<Listener>(tray, "window");
            var list = (ListView)NamedControl(history, "剪贴板历史记录");
            int hotkey = TrayField<int>(tray, "hotKeyId");
            Need(hotkey != 0, "the isolated runner registered its history shortcut");
            var old = store.Add("原始收藏项");
            store.SetFavorite(old.Id, true, "较早的收藏");
            FocusSource(source, pid, 0, true);
            Call(source, GrantForeground);
            const string fresh = "面板开启前刚复制的文本";
            PublishNative(history.Handle, 13, System.Text.Encoding.Unicode.GetBytes(fresh + "\0"), 0, null);
            Call(listener.Handle, 0x0312, hotkey);
            Need(history.Visible && list.Items[0].Text.Contains(fresh) && list.SelectedIndices[0] == 0,
                "immediate hotkey sees the latest clipboard ahead of a favorite");
            Need(history.TryTakeNumber(Keys.D2, false), "take old favorite via panel");
            Clip promoted = store.Search("", null, null, false, 0)[0];
            Need(promoted.Id == old.Id && promoted.CopiedUtc > old.CopiedUtc && promoted.Name == "较早的收藏" &&
                store.Search("", null, null, false, 0).Count == 2, "native copy promotes the selected ID without another record");

            FocusSource(source, pid, 0, true);
            Call(source, GrantForeground);
            const string delayed = "临时锁住的最新文本";
            PublishNative(history.Handle, 13, System.Text.Encoding.Unicode.GetBytes(delayed + "\0"), 0, null);
            Need(Call(source, HoldClipboard) == 1, "independent test process acquired clipboard lock");
            try
            {
                Call(listener.Handle, 0x0312, hotkey);
                Pump(780); // Longer than the original eight fast retries.
                Need(history.Visible && store.Search(delayed, null, null, false, 0).Count == 0, "locked revision waits");
                uint pending = Native.GetClipboardSequenceNumber();
                Need(history.TryTakeNumber(Keys.D1, false) && history.Visible && Native.GetClipboardSequenceNumber() == pending &&
                    store.Find(old.Id).CopiedUtc == promoted.CopiedUtc, "number shortcut cannot overwrite an unread revision");
            }
            finally { Need(Call(source, ReleaseClipboard) == 1, "test process released clipboard"); }
            WaitFor(delegate { return list.VirtualListSize > 0 && list.Items[0].Text.Contains(delayed) &&
                    list.SelectedIndices.Count == 1 && list.SelectedIndices[0] == 0; },
                "released revision replaces and selects the visible head", 3500);
            const string justBeforeEnter = "回车前一刻刚复制";
            PublishNative(history.Handle, 13, System.Text.Encoding.Unicode.GetBytes(justBeforeEnter + "\0"), 0, null);
            var enter = Message.Create(history.Handle, 0x0100, (IntPtr)Keys.Enter, (IntPtr)1);
            var handler = typeof(HistoryWindow).GetMethod("ProcessCmdKey", System.Reflection.BindingFlags.Instance |
                System.Reflection.BindingFlags.NonPublic);
            bool consumed = (bool)handler.Invoke(history, new object[] { enter, Keys.Enter });
            Need(consumed && !history.Visible && Clipboard.GetText() == justBeforeEnter &&
                store.Search("", null, null, false, 0)[0].Text == justBeforeEnter,
                "Enter resolves the latest external revision immediately before choosing the selection");
        }

        private static Control NamedControl(Control root, string name)
        {
            if (root.AccessibleName == name) return root;
            foreach (Control child in root.Controls)
            {
                Control found = NamedControl(child, name);
                if (found != null) return found;
            }
            return null;
        }

        private static void CheckSettingsDialog(TrayApp tray)
        {
            Exception error = null;
            bool inspected = false;
            using (var timer = new System.Windows.Forms.Timer { Interval = 45 })
            {
                timer.Tick += delegate
                {
                    Form settings = TrayField<Form>(tray, "settings");
                    if (settings == null || !settings.Visible) return;
                    timer.Stop();
                    try
                    {
                        settings.Size = settings.MinimumSize;
                        var tabs = (TabControl)NamedControl(settings, "设置分类");
                        Need(tabs.TabPages.Count == 2 && tabs.SelectedTab.Text == "历史与存储",
                            "settings group history/storage and shortcut/paste controls");
                        var budget = (ComboBox)NamedControl(tabs.SelectedTab, "容量上限");
                        tabs.SelectedTab.ScrollControlIntoView(budget);
                        Need(budget.Focus() && budget.Focused && budget.SelectedItem.ToString() == "不限",
                            "storage budget reachable in compact settings");
                        tabs.SelectedIndex = 1;
                        var key = (ComboBox)NamedControl(tabs.SelectedTab, "主键");
                        tabs.SelectedTab.ScrollControlIntoView(key);
                        Need(key.Focus() && key.Focused && key.SelectedItem != null,
                            "shortcut editor reachable by keyboard in compact settings");
                        inspected = true;
                    }
                    catch (Exception ex) { error = ex; }
                    finally { settings.Close(); }
                };
                timer.Start();
                foreach (ToolStripItem item in TrayField<ContextMenuStrip>(tray, "menu").Items)
                    if (item.Text == "设置…") { item.PerformClick(); break; }
            }
            if (error != null) throw error;
            Need(inspected, "tray settings modal opened on the isolated desktop");
        }

        private static void FocusSource(IntPtr source, uint pid, int index, bool clear)
        {
            // Grant activation only between the two test processes.
            AllowSetForegroundWindow(pid);
            Call(source, Prepare, index, clear ? 0 : 1);
            WaitFor(delegate { return Native.GetForegroundWindow() == source && (Call(source, State) & (1 << index)) != 0; },
                "target window did not gain the requested focus", 1800);
        }

        private static void ShowPanel(HistoryWindow panel, IntPtr source)
        {
            Call(source, GrantForeground);
            panel.ShowHistory();
            Native.SetForegroundWindow(panel.Handle);
            WaitFor(delegate { return Native.GetForegroundWindow() == panel.Handle; }, "test panel did not become foreground", 1800);
        }

        private static void CheckClipboard(IntPtr owner)
        {
            uint prior = Native.GetClipboardSequenceNumber();
            Clipboard.SetText(Sample, TextDataFormat.UnicodeText);
            uint revision;
            string text;
            Need(ClipboardReader.TryRead(owner, prior, out revision, out text) && revision != prior && text == Sample,
                "plain Unicode text was not captured");
            var data = new DataObject();
            data.SetText(Sample, TextDataFormat.UnicodeText);
            using (var marker = new MemoryStream(new byte[] { 1 }))
            {
                data.SetData("ExcludeClipboardContentFromMonitorProcessing", false, marker);
                Clipboard.SetDataObject(data, true, 5, 30);
            }
            prior = revision;
            Need(ClipboardReader.TryRead(owner, prior, out revision, out text) && revision != prior && text == null,
                "privacy-marked clipboard was not suppressed");
            prior = revision;
            uint written = WriteMarked(owner);
            Need(ClipboardReader.TryRead(owner, prior, out revision, out text) && revision == written && text == null,
                "restored text was recorded a second time");
        }

        private static CapturedItem CaptureStable(IntPtr owner, uint previous)
        {
            CapturedItem result = null;
            uint revision;
            WaitFor(delegate { return ClipboardReader.TryReadItem(owner,previous,out revision,out result) && revision != previous; },
                "clipboard did not stabilize",2000);
            return result;
        }

        private static byte[] RawFormat(IntPtr owner, uint format)
        {
            if (!Native.OpenClipboard(owner)) return null;
            try
            {
                IntPtr handle = Native.GetClipboardData(format);
                if (handle == IntPtr.Zero) return null;
                ulong count = Native.GlobalSize(handle).ToUInt64();
                if (count == 0 || count > 1000000) return null;
                IntPtr pointer = Native.GlobalLock(handle);
                if (pointer == IntPtr.Zero) return null;
                try { var bytes = new byte[(int)count]; Marshal.Copy(pointer,bytes,0,bytes.Length); return bytes; }
                finally { Native.GlobalUnlock(handle); }
            }
            finally { Native.CloseClipboard(); }
        }

        private static void CheckMediaClipboard(IntPtr owner, IntPtr consumer, string temp)
        {
            var store = new HistoryStore(Path.Combine(temp,"media-test"));
            byte[] bytes;
            using (var bitmap = new Bitmap(3,2,PixelFormat.Format32bppArgb))
            using (var stream = new MemoryStream())
            {
                bitmap.SetPixel(1,0,Color.FromArgb(95,176,64,43));
                bitmap.SetPixel(2,1,Color.FromArgb(255,91,43,210));
                bitmap.Save(stream,ImageFormat.Png);
                bytes = stream.ToArray();
            }
            uint before = Native.GetClipboardSequenceNumber();
            var foreign = new DataObject();
            using (var png = new MemoryStream(bytes))
            {
                foreign.SetData("PNG",false,png);
                foreign.SetText("网页图像的替代文字");
                Clipboard.SetDataObject(foreign,true);
            }
            var captured = CaptureStable(owner,before);
            Need(captured != null && captured.Png != null && captured.Text == null,"native PNG capture takes priority over alt text");
            captured.Save(store);
            Clip image = store.Search("",null,null,false,3)[0];
            before = Native.GetClipboardSequenceNumber();
            byte[] marker = MediaClipboard.Write(store,image);
            Need(ClipboardReader.ConfirmedWrite(owner,marker) != 0 && CaptureStable(owner,before) == null,"own image suppression");
            Need(Call(consumer,InspectImage) == 1,"independent GetImage/registered PNG consumer: dimensions and exact alpha");
            byte[] v5 = RawFormat(owner,17);
            Need(v5 != null && BitConverter.ToInt32(v5,0) == 124 && BitConverter.ToInt32(v5,8) == -2 &&
                 BitConverter.ToUInt32(v5,52) == 0xff000000 && v5[128] == 43 && v5[129] == 64 && v5[130] == 176 && v5[131] == 95,
                 "native DIBV5 BGRA, top-down order and explicit alpha mask");

            // Foreign 24-bit bottom-up CF_DIB plus a broken preferred PNG. Row padding is intentional.
            var dib = new byte[48];
            Buffer.BlockCopy(BitConverter.GetBytes(40),0,dib,0,4);
            Buffer.BlockCopy(BitConverter.GetBytes(1),0,dib,4,4);
            Buffer.BlockCopy(BitConverter.GetBytes(2),0,dib,8,4);
            dib[12]=1; dib[14]=24; dib[40]=91; dib[41]=32; dib[42]=33; dib[44]=11; dib[45]=66; dib[46]=122;
            before = Native.GetClipboardSequenceNumber();
            PublishNative(owner,Native.RegisterClipboardFormat("PNG"),new byte[] { 1 },8,dib);
            captured = CaptureStable(owner,before);
            Need(captured != null && captured.Png != null,"DIB fallback");
            using (var input = new MemoryStream(captured.Png))
            using (var bmp = new Bitmap(input))
                Need(bmp.GetPixel(0,0).ToArgb() == Color.FromArgb(255,122,66,11).ToArgb(),"DIB BGR conversion and orientation");

            // Invalid dimensions must not leak an accompanying alt-text record; privacy markers win even with valid PNG.
            foreach (bool privacy in new bool[] { false,true })
            {
                before = Native.GetClipboardSequenceNumber();
                byte[] encoded = (byte[])bytes.Clone();
                if (!privacy) encoded[16] = 64;
                var skipped = new DataObject();
                using (var png = new MemoryStream(encoded))
                using (var disallow = new MemoryStream(new byte[4]))
                {
                    skipped.SetData("PNG",false,png);
                    skipped.SetText("不得记录标签");
                    if (privacy) skipped.SetData("CanIncludeInClipboardHistory",false,disallow);
                    Clipboard.SetDataObject(skipped,true);
                }
                Need(CaptureStable(owner,before) == null,"invalid/private image stayed out of history");
            }

            // A partially invalid shell list and a text summary must not yield either a partial list or text.
            byte[] names = System.Text.Encoding.Unicode.GetBytes(@"C:\synthetic.txt" + "\0relative.txt\0\0");
            var invalidDrop = new byte[20 + names.Length];
            invalidDrop[0] = 20; invalidDrop[16] = 1;
            Buffer.BlockCopy(names,0,invalidDrop,20,names.Length);
            before = Native.GetClipboardSequenceNumber();
            PublishNative(owner,15,invalidDrop,13,System.Text.Encoding.Unicode.GetBytes("摘要\0"));
            Need(CaptureStable(owner,before) == null,"invalid member never falls back to a partial group or its text");
            string file = Path.Combine(temp,"先.txt"), folder = Path.Combine(temp,"后目录");
            File.WriteAllText(file,"fixture"); Directory.CreateDirectory(folder);
            var paths = new StringCollection(); paths.Add(file); paths.Add(folder);
            before = Native.GetClipboardSequenceNumber();
            var copied = new DataObject(); copied.SetFileDropList(paths);
            using (var move = new MemoryStream(BitConverter.GetBytes(2)))
            {
                copied.SetData("Preferred DropEffect",false,move);
                Clipboard.SetDataObject(copied,true);
            }
            captured = CaptureStable(owner,before);
            Need(captured != null && captured.Paths != null && captured.Paths.Length == 2 &&
                 captured.Paths[0] == file && captured.Paths[1] == folder,"complete ordered CF_HDROP capture");
            captured.Save(store);
            Clip files = store.Search("",null,null,false,4)[0];
            before = Native.GetClipboardSequenceNumber();
            marker = MediaClipboard.Write(store,files);
            Need(Call(consumer,InspectFiles) == 1 && Native.IsClipboardFormatAvailable(15),"second process received ordered CF_HDROP and COPY only");
            Need(ClipboardReader.ConfirmedWrite(owner,marker) != 0 && CaptureStable(owner,before) == null,"own file group suppression");
            Clipboard.SetText("保留此剪贴板");
            before = Native.GetClipboardSequenceNumber();
            Directory.Move(folder,Path.Combine(temp,"移走"));
            bool refused = false;
            try { MediaClipboard.Write(store,files); } catch (FileNotFoundException) { refused = true; }
            Need(refused && Native.GetClipboardSequenceNumber() == before && Clipboard.GetText() == "保留此剪贴板",
                "one missing path aborts the group before any clipboard change");
        }

        // Native foreign-producer fixtures, used exclusively on the disposable Windows CI desktop.
        private static void PublishNative(IntPtr owner, uint format1, byte[] data1, uint format2, byte[] data2)
        {
            Need(Native.OpenClipboard(owner),"open fixture clipboard");
            try
            {
                Need(EmptyClipboard(),"empty fixture clipboard");
                PutNative(format1,data1);
                if (format2 != 0) PutNative(format2,data2);
            }
            finally { Native.CloseClipboard(); }
        }

        private static void PutNative(uint format, byte[] value)
        {
            IntPtr handle = GlobalAlloc(2,new UIntPtr((uint)value.Length));
            Need(handle != IntPtr.Zero,"allocate native clipboard fixture");
            try
            {
                IntPtr pointer = Native.GlobalLock(handle);
                Need(pointer != IntPtr.Zero,"lock fixture");
                try { Marshal.Copy(value,0,pointer,value.Length); }
                finally { Native.GlobalUnlock(handle); }
                Need(SetClipboardData(format,handle) != IntPtr.Zero,"set native fixture format");
                handle = IntPtr.Zero; // System owns it now.
            }
            finally { if (handle != IntPtr.Zero) GlobalFree(handle); }
        }

        [DllImport("kernel32.dll")] private static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
        [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr handle);
        [DllImport("user32.dll")] private static extern bool EmptyClipboard();
        [DllImport("user32.dll")] private static extern IntPtr SetClipboardData(uint format, IntPtr handle);

        private static uint WriteMarked(IntPtr owner)
        {
            byte[] nonce = Guid.NewGuid().ToByteArray();
            var data = new DataObject();
            data.SetText(Sample, TextDataFormat.UnicodeText);
            using (var marker = new MemoryStream(nonce))
            {
                data.SetData(ClipboardReader.OwnFormat, false, marker);
                Clipboard.SetDataObject(data, true, 5, 30);
            }
            uint revision = ClipboardReader.ConfirmedWrite(owner, nonce);
            Need(revision != 0, "could not confirm this synthetic clipboard write");
            return revision;
        }

        private static int Call(IntPtr window, int message, int arg = 0, int detail = 0)
        {
            UIntPtr result;
            Need(SendMessageTimeout(window, (uint)message, new IntPtr(arg), new IntPtr(detail), 0x22,
                message == InspectImage || message == InspectFiles ? 3500u : 900u, out result) != IntPtr.Zero, "target window failed to answer test coordination message " + message);
            return (int)result.ToUInt32();
        }

        private static void WaitFor(Func<bool> predicate, string failure, int milliseconds)
        {
            var clock = Stopwatch.StartNew();
            do { Application.DoEvents(); if (predicate()) return; Thread.Sleep(15); } while (clock.ElapsedMilliseconds < milliseconds);
            throw new InvalidOperationException(failure);
        }
        private static void Pump(int milliseconds)
        {
            var clock = Stopwatch.StartNew();
            while (clock.ElapsedMilliseconds < milliseconds) { Application.DoEvents(); Thread.Sleep(15); }
        }
        private static void Need(bool ok, string failure) { if (!ok) throw new InvalidOperationException(failure); }

        [DllImport("user32.dll")] private static extern bool AllowSetForegroundWindow(uint pid);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr SendMessageTimeout(IntPtr window, uint message, IntPtr w, IntPtr l, uint flags, uint timeout, out UIntPtr result);
    }
}
