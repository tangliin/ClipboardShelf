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
        private const int InspectImage = 0x8005, InspectFiles = 0x8006;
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
                PutNative(format1,data1); PutNative(format2,data2);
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
