using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace ClipboardShelf
{
    internal sealed class OcrReply
    {
        internal string Kind, Profile, Text;
        internal OcrReply(string kind, string profile, string text)
        { Kind = kind; Profile = profile; Text = text; }
    }

    internal static class WindowsOcr
    {
        private static readonly Lazy<string> command = new Lazy<string>(delegate {
            using (var stream = Assembly.GetExecutingAssembly().GetManifestResourceStream("ClipboardShelf.OcrWorker.ps1"))
            using (var reader = new StreamReader(stream, Encoding.UTF8))
                return Convert.ToBase64String(Encoding.Unicode.GetBytes(reader.ReadToEnd()));
        });

        internal static OcrReply Run(byte[] png, CancellationToken cancel)
        {
            string host = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(host)) return new OcrReply("UNAVAILABLE", "", "system");
            cancel.ThrowIfCancellationRequested();
            var info = new ProcessStartInfo(host, "-NoLogo -NoProfile -NonInteractive -EncodedCommand " + command.Value) {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true
            };
            using (var process = Process.Start(info))
            using (var deadline = CancellationTokenSource.CreateLinkedTokenSource(cancel))
            {
                deadline.CancelAfter(TimeSpan.FromSeconds(65));
                using (deadline.Token.Register(delegate {
                    try { if (!process.HasExited) process.Kill(); }
                    catch (InvalidOperationException) { }
                    catch (System.ComponentModel.Win32Exception) { }
                }))
                {
                    var stdout = process.StandardOutput.ReadToEndAsync();
                    var stderr = process.StandardError.ReadToEndAsync();
                    // Framework may already have emitted the console encoding's preamble when it
                    // created StandardInput. Use its text writer for both the header and the body.
                    try
                    {
                        using (var input = process.StandardInput)
                        {
                            input.AutoFlush = false;
                            if (png == null) input.WriteLine("PROBE");
                            else
                            {
                                input.WriteLine("PNG " + png.Length.ToString(System.Globalization.CultureInfo.InvariantCulture));
                                const int chunk = 48 * 1024;
                                for (int i = 0; i < png.Length; i += chunk)
                                    input.WriteLine(Convert.ToBase64String(png, i, Math.Min(chunk, png.Length - i)));
                            }
                        }
                    }
                    catch (IOException)
                    {
                        // The worker may report an unavailable system before reading the payload.
                        // Its reply, exit code and the deadline below still have to be checked.
                    }
                    process.WaitForExit();
                    Task.WaitAll(stdout, stderr);
                    cancel.ThrowIfCancellationRequested();
                    if (deadline.IsCancellationRequested) throw new TimeoutException();
                    using (var reader = new StringReader(stdout.Result))
                    {
                        string kind = reader.ReadLine(), profile = reader.ReadLine(), text = reader.ReadLine();
                        if (process.ExitCode != 0 || profile == null || text == null ||
                            (kind != "OK" && kind != "UNAVAILABLE" && kind != "ERROR"))
                            throw new IOException("系统识别组件没有返回有效结果。");
                        return new OcrReply(kind, Encoding.UTF8.GetString(Convert.FromBase64String(profile)),
                            Encoding.UTF8.GetString(Convert.FromBase64String(text)));
                    }
                }
            }
        }
    }

    // Tick and all store mutations run on the UI thread. Only the immutable image payload and
    // local recognition engine are accessed by the worker. A late result can never recreate a clip.
    internal sealed class ImageOcrIndexer : IDisposable
    {
        private readonly HistoryStore store;
        private readonly Func<byte[], CancellationToken, OcrReply> recognize;
        private readonly CancellationTokenSource stop = new CancellationTokenSource();
        private readonly HashSet<Guid> failed = new HashSet<Guid>();
        private Queue<Clip> pending = new Queue<Clip>();
        private Task<OcrReply> work;
        private Clip working;
        private long queuedRevision = -1;
        private DateTime probeAfter;
        private string profile;
        private bool disposed;
        public string Status { get; private set; }

        internal ImageOcrIndexer(HistoryStore store) : this(store, WindowsOcr.Run) { }

        internal ImageOcrIndexer(HistoryStore store, Func<byte[], CancellationToken, OcrReply> recognize)
        {
            this.store = store;
            this.recognize = recognize;
            Status = "等待本机文字识别。";
        }

        private static string Ready(string languages)
        {
            bool en = languages.IndexOf("en", StringComparison.OrdinalIgnoreCase) >= 0;
            bool zh = languages.IndexOf("zh", StringComparison.OrdinalIgnoreCase) >= 0;
            if (en && zh) return "本机中英文文字识别已启用。";
            return (zh ? "已启用中文识别。" : "已启用英文识别。") + "可在 Windows 语言选项中安装另一种语言的 OCR 功能。";
        }

        public bool Tick()
        {
            if (disposed) return false;
            bool changed = false;
            if (work != null)
            {
                if (!work.IsCompleted) return false;
                try
                {
                    OcrReply reply = work.GetAwaiter().GetResult();
                    if (reply.Kind == "UNAVAILABLE")
                    {
                        Status = reply.Text == "language" ? "未找到中文或英文 OCR 语言包，请在 Windows 设置的语言选项中安装文字识别。" :
                            "此系统的本地文字识别不可用，请检查 Windows OCR 组件及语言包。";
                        profile = null; pending.Clear();
                        probeAfter = DateTime.UtcNow.AddMinutes(15);
                    }
                    else if (reply.Kind != "OK" || String.IsNullOrEmpty(reply.Profile)) throw new IOException();
                    else
                    {
                        profile = reply.Profile;
                        Status = Ready(profile);
                        if (working != null)
                            changed = store.SetOcrText(working.Id, working.ImageHash, reply.Text, profile);
                    }
                }
                catch (Exception)
                {
                    if (working != null) failed.Add(working.Id);
                    else { profile = null; probeAfter = DateTime.UtcNow.AddMinutes(15); }
                    Status = working == null ? "无法启动系统文字识别，稍后会重试。" : "图片文字识别未完成，稍后会重试。";
                }
                finally { work = null; working = null; }
            }
            if (!store.HasImages) return changed;
            if (DateTime.UtcNow >= probeAfter)
            {
                profile = null;
                failed.Clear();
                pending.Clear();
                queuedRevision = -1;
                probeAfter = DateTime.UtcNow.AddMinutes(15);
                Start(null);
                return changed;
            }
            if (profile == null) return changed;
            // A newly copied screenshot should not wait behind an entire imported library.
            if (queuedRevision != store.ImageRevision)
            {
                pending = store.PendingOcr(profile, failed);
                queuedRevision = store.ImageRevision;
            }
            while (pending.Count != 0)
            {
                Clip clip = store.Find(pending.Dequeue().Id);
                if (clip == null || clip.Kind != 3 || clip.OcrProfile == profile || failed.Contains(clip.Id)) continue;
                Start(clip);
                break;
            }
            return changed;
        }

        private void Start(Clip clip)
        {
            working = clip;
            if (clip != null) Status = Ready(profile) + " 正在后台识别图片。";
            CancellationToken token = stop.Token;
            work = Task.Run(delegate {
                token.ThrowIfCancellationRequested();
                return recognize(clip == null ? null : store.ReadImage(clip), token);
            }, token);
        }

        public void Dispose()
        {
            if (disposed) return;
            disposed = true;
            stop.Cancel();
            if (work == null) stop.Dispose();
            else work.ContinueWith(delegate(Task<OcrReply> finished) {
                if (finished.IsFaulted) GC.KeepAlive(finished.Exception);
                stop.Dispose();
            }, TaskScheduler.Default);
            pending.Clear();
        }
    }
}
