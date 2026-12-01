using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using FormsTimer = System.Windows.Forms.Timer;

namespace ClipboardShelf
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            bool first;
            using (var singleton = new Mutex(true, @"Local\ClipboardShelf.Windows", out first))
            {
                if (!first)
                {
                    MessageBox.Show("拾贴已经在运行，可从系统托盘打开。", "拾贴");
                    return;
                }
                try
                {
                    Application.EnableVisualStyles();
                    Application.SetCompatibleTextRenderingDefault(false);
                    string directory = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ClipboardShelf");
                    using (var tray = new TrayApp(directory)) Application.Run(tray);
                }
                catch (Exception ex)
                {
                    MessageBox.Show("拾贴无法运行。\n" + ex.Message, "拾贴", MessageBoxButtons.OK, MessageBoxIcon.Error);
                }
                finally { singleton.ReleaseMutex(); }
            }
        }
    }

    internal sealed class TrayApp : ApplicationContext
    {
        private readonly HistoryStore store;
        private readonly HistoryWindow history;
        private readonly Listener window;
        private readonly NotifyIcon icon;
        private readonly Icon image;
        private readonly ContextMenuStrip menu = new ContextMenuStrip();
        private readonly FormsTimer retry = new FormsTimer { Interval = 45 };
        private readonly FormsTimer prune = new FormsTimer { Interval = 15 * 60 * 1000 };
        private readonly ToolStripMenuItem pause = new ToolStripMenuItem("暂停记录");
        private readonly ToolStripMenuItem show = new ToolStripMenuItem("打开历史记录");
        private readonly string shortcutPath;
        private Shortcut shortcut;
        private int hotKeyId;
        private uint lastSequence;
        private int remainingAttempts;
        private bool paused;
        private bool closing;
        private Form settings;
        private readonly AutoPaste autoPaste = new AutoPaste();
        private readonly string autoPastePath;
        private bool autoPasteEnabled;
        private DateTime lastStorageWarning = DateTime.MinValue;

        private readonly PasteQueue queue = new PasteQueue();
        private readonly ToolStripMenuItem queueMenu = new ToolStripMenuItem("连续粘贴");
        private readonly ToolStripMenuItem queueCommand = new ToolStripMenuItem();
        private readonly ToolStripMenuItem queueSkip = new ToolStripMenuItem("跳过此条");
        private readonly ToolStripMenuItem queueCancel = new ToolStripMenuItem("取消队列");
        private const int QueueHotKeyId = 3;
        private bool queueKeyRegistered;
        private bool queueKeyTried;
        private bool handlingQueueCommand;
        private readonly ImageOcrIndexer ocr;
        private readonly FormsTimer ocrTimer = new FormsTimer { Interval = 1100 };

        public TrayApp(string directory)
        {
            store = new HistoryStore(directory);
            shortcutPath = Path.Combine(directory, "shortcut.txt");
            shortcut = Shortcut.Read(shortcutPath);
            history = new HistoryWindow(store, CopyOriginal, ShowSettings);
            autoPastePath = Path.Combine(directory, "auto-paste.enabled");
            autoPasteEnabled = File.Exists(autoPastePath);
            history.ConfigureAutoPaste(delegate { return autoPasteEnabled; }, SetAutoPaste);
            ocr = new ImageOcrIndexer(store);
            history.SetClipboardSync(SyncClipboard);
            history.ConfigureOcr(delegate { return ocr.Status; }, delegate(string text)
            {
                if (!SyncClipboard()) throw new InvalidOperationException("正在读取最新复制，请稍后再试。");
                MediaClipboard.WriteText(text);
            });
            history.ConfigureQueue(queue, QueueCommand);
            ocrTimer.Tick += delegate
            {
                try { if (ocr.Tick()) history.RefreshHistory(); }
                catch (IOException) { WarnStorage(); }
                catch (UnauthorizedAccessException) { WarnStorage(); }
            };
            ocrTimer.Start();
            history.VisibleChanged += delegate
            {
                // UseSelection hides the panel immediately before invoking CopyOriginal.
                // A plain dismissal has no AfterCopy and must discard its captured target.
                if (history.Visible || closing || !history.IsHandleCreated) return;
                long session = autoPaste.Session;
                history.BeginInvoke(new Action(delegate { if (autoPaste.Session == session) autoPaste.Cancel(); }));
            };
            window = new Listener(ClipboardChanged, OnHotKey);
            if (!Native.AddClipboardFormatListener(window.Handle)) throw new Win32Exception(Marshal.GetLastWin32Error());
            // A queued notification for the pre-launch clipboard must not capture that old content.
            lastSequence = Native.GetClipboardSequenceNumber();
            retry.Tick += delegate { retry.Stop(); ReadCurrent(); };
            prune.Tick += delegate
            {
                try { store.Prune(); history.RefreshHistory(); }
                catch (Exception) { WarnStorage(); }
            };
            prune.Start();
            image = Icon.ExtractAssociatedIcon(Application.ExecutablePath);
            if (image != null) history.Icon = image;
            icon = new NotifyIcon { Icon = image ?? SystemIcons.Application, Text = "拾贴", ContextMenuStrip = menu };
            show.Click += delegate { OpenHistory(); };
            pause.Click += delegate
            {
                paused = !paused;
                retry.Stop();
                remainingAttempts = 0;
                lastSequence = Native.GetClipboardSequenceNumber();
                if (paused && queue.Collecting) queue.Cancel();
                pause.Checked = paused;
                pause.Text = paused ? "继续记录" : "暂停记录";
                icon.Text = paused ? "拾贴 · 已暂停" : "拾贴";
            };
            menu.Items.Add(show);
            queueMenu.DropDownItems.AddRange(new ToolStripItem[] { queueCommand, queueSkip, queueCancel });
            queueCommand.Click += delegate { QueueCommand(); };
            queueSkip.Click += delegate { queue.Skip(); };
            queueCancel.Click += delegate { queue.Cancel(); };
            queue.Changed += SyncQueue;
            menu.Items.Add(queueMenu);
            menu.Items.Add(pause);
            menu.Items.Add("设置…", null, delegate { ShowSettings(); });
            menu.Items.Add("反馈与建议…", null, delegate
            {
                try { Process.Start(new ProcessStartInfo("https://github.com/tangliin/ClipboardShelf/issues") { UseShellExecute = true }); }
                catch (Win32Exception) { Notify("无法打开默认浏览器。"); }
            });
            menu.Items.Add(new ToolStripSeparator());
            menu.Items.Add("退出拾贴", null, delegate { ExitThread(); });
            icon.MouseClick += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button == MouseButtons.Left) OpenHistory();
            };
            icon.Visible = true;
            if (Register(shortcut, 1)) hotKeyId = 1;
            else Notify("全局快捷键未能注册，请从托盘打开“设置”更换组合。");
            UpdateShortcutLabel();
            SyncQueue();
        }

        private void Notify(string text)
        {
            icon.ShowBalloonTip(4500, "拾贴", text, ToolTipIcon.Info);
        }

        private void WarnStorage()
        {
            if (DateTime.UtcNow - lastStorageWarning < TimeSpan.FromMinutes(2)) return;
            lastStorageWarning = DateTime.UtcNow;
            Notify("历史记录读写失败，请检查本地存储空间和文件权限。");
        }

        private void ClipboardChanged()
        {
            if (paused || closing || Native.GetClipboardSequenceNumber() == lastSequence) return;
            remainingAttempts = 8;
            retry.Stop();
            retry.Interval = 45;
            ReadCurrent();
        }

        private void ReadCurrent()
        {
            if (paused || closing || remainingAttempts == 0) return;
            --remainingAttempts;
            CapturedItem item;
            uint sequence;
            if (!ClipboardReader.TryReadItem(window.Handle, lastSequence, out sequence, out item))
            {
                // Another process may keep the clipboard locked past the quick retry window.
                // While the history is open, pick up that same revision once it becomes readable.
                if (remainingAttempts == 0 && history.Visible) { remainingAttempts = 1; retry.Interval = 500; }
                if (remainingAttempts > 0) retry.Start();
                return;
            }
            lastSequence = sequence;
            if (item == null) return;
            try { queue.Record(item.Save(store), sequence); history.RefreshAfterCopy(); }
            catch (Exception) { WarnStorage(); }
        }

        private bool SyncClipboard()
        {
            if (closing) return false;
            if (paused) return true;
            ClipboardChanged();
            return Native.GetClipboardSequenceNumber() == lastSequence;
        }

        private void OpenHistory()
        {
            if (settings != null) { settings.Activate(); return; }
            if (!history.Enabled) { history.ShowHistory(); return; }
            autoPaste.Capture(autoPasteEnabled);
            ClipboardChanged(); // WM_HOTKEY can arrive before the clipboard update notification.
            history.ShowHistory();
        }

        private byte[] RestoreClip(Clip clip)
        {
            byte[] nonce = MediaClipboard.Write(store, clip);
            // The own-format marker keeps this write out of capture and the ordered paste queue.
            // Once Windows accepted the payload, a metadata failure must not resend it.
            try { store.MarkCopied(clip.Id); }
            catch (Exception) { WarnStorage(); }
            return nonce;
        }

        private void CopyOriginal(Clip clip)
        {
            autoPaste.BeginCopy(); // Claim the selection before OLE can pump the queued panel dismissal.
            byte[] nonce;
            try { nonce = RestoreClip(clip); }
            catch { autoPaste.Cancel(); throw; }
            // Existing focus verification is for editable text, not Explorer or image-editor canvases.
            bool direct = autoPasteEnabled && clip.Kind < 3;
            uint sequence = direct ? ClipboardReader.ConfirmedWrite(window.Handle,nonce) : 0;
            autoPaste.AfterCopy(direct,sequence,delegate(string hint)
            {
                history.ShowPasteHint(hint);
                if (autoPasteEnabled && !history.Visible && !closing) Notify(hint);
            });
        }

        private void SyncQueue()
        {
            if (queue.Ready && !queueKeyTried)
            {
                queueKeyTried = true;
                if ((shortcut.Modifiers & 4) == 0)
                    queueKeyRegistered = Register(new Shortcut(shortcut.Modifiers | 4u, shortcut.Key), QueueHotKeyId);
            }
            else if (!queue.Ready && queueKeyTried)
            {
                if (queueKeyRegistered) Native.UnregisterHotKey(window.Handle, QueueHotKeyId);
                queueKeyTried = queueKeyRegistered = false;
            }
            string chord = queueKeyRegistered ? new Shortcut(shortcut.Modifiers | 4u, shortcut.Key).ToString() : "";
            queue.Hint = chord.Length > 0 ? chord + " 复制下一条" : "可从面板或托盘复制下一条";
            queueMenu.Text = queue.Collecting || queue.Ready ? "连续粘贴 · " + queue.Progress : "连续粘贴";
            queueCommand.Text = queue.Collecting ? (queue.Total == 0 ? "结束收集" : "结束并复制第一条") :
                queue.Ready ? "复制下一条" : "开始收集新复制的内容";
            queueCommand.ShortcutKeyDisplayString = chord;
            queueSkip.Visible = queue.Failed;
            queueCancel.Visible = queue.Ready || queue.Collecting;
            history.RefreshQueue();
        }

        private void QueueCommand()
        {
            if (handlingQueueCommand) return;
            handlingQueueCommand = true;
            try { RunQueueCommand(); }
            finally { handlingQueueCommand = false; }
        }

        private void RunQueueCommand()
        {
            if (settings != null || !history.Enabled || closing) return;
            if (!queue.Collecting && !queue.Ready)
            {
                if (paused) { Notify("请先在托盘选择「继续记录」。"); return; }
                queue.Start(Native.GetClipboardSequenceNumber());
                if (history.Visible) { history.Hide(); autoPaste.Dismiss(); }
                Notify("已开始收集。依次复制所需内容，再从面板或托盘结束收集。");
                return;
            }
            if (!SyncClipboard())
            {
                const string pending = "正在读取最新复制，请稍后再取用。";
                history.ShowPasteHint(pending);
                Notify(pending);
                return;
            }
            if (queue.Collecting)
            {
                if (queue.Total == 0) { queue.Cancel(); Notify("收集已结束，没有新的记录。"); return; }
                queue.Finish();
            }

            bool wasVisible = history.Visible;
            if (!wasVisible) autoPaste.Capture(false);
            if (wasVisible) history.Hide();
            autoPaste.BeginCopy();
            try
            {
                bool wrote = queue.Take(delegate(Guid id)
                {
                    var clip = store.Find(id);
                    if (clip == null) throw new InvalidOperationException("这条记录已被清理，可重试、跳过或取消。");
                    RestoreClip(clip);
                });
                if (!wrote) return;
            }
            catch (Exception ex)
            {
                autoPaste.Cancel();
                if (wasVisible) history.ShowHistory();
                history.ShowPasteHint("取用失败：" + ex.Message);
                Notify("取用失败，队列仍停在此条。可从面板或托盘重试、跳过或取消。");
                return;
            }
            // A queue selection always waits for the user's own Ctrl+V, even in automatic text-paste mode.
            autoPaste.AfterCopy(false, 0, delegate { });
            string progress = "已复制第 " + queue.Taken + " / " + queue.Total + " 条，请在目标按 Ctrl+V。";
            history.ShowPasteHint(progress);
            Notify(progress + (queue.Ready ? queue.Hint + "。" : "队列已完成。"));
        }

        private void SetAutoPaste(bool enabled)
        {
            if (enabled) File.WriteAllText(autoPastePath, "1"); else File.Delete(autoPastePath);
            autoPaste.Cancel();
            autoPasteEnabled = enabled;
        }

        private void OnHotKey(int id)
        {
            if (closing || settings != null || !history.Enabled) return;
            if (id == QueueHotKeyId)
            {
                if (queue.Ready && queueKeyRegistered) QueueCommand();
                return;
            }
            if (id == 0 || id != hotKeyId) return;
            if (history.Visible && history.Enabled && history.ContainsFocus && settings == null)
            {
                // Windows delivers the registered chord as WM_HOTKEY instead of a local key event.
                if (shortcut.Modifiers == 2 && history.TryTakeNumber(shortcut.Key, false)) return;
                history.Hide();
                autoPaste.Dismiss();
                return;
            }
            OpenHistory();
        }

        private bool Register(Shortcut chord, int id)
        {
            return Native.RegisterHotKey(window.Handle, id, chord.Modifiers | 0x4000u, (uint)chord.Key);
        }

        private void UpdateShortcutLabel()
        {
            show.ShortcutKeyDisplayString = hotKeyId == 0 ? "" : shortcut.ToString();
        }

        private void ApplyShortcut(Shortcut candidate)
        {
            if (hotKeyId != 0 && candidate.Equals(shortcut)) return;
            int newId = hotKeyId == 1 ? 2 : 1;
            // A queue's temporary chord must not prevent the user from choosing that key for history.
            bool wasQueueChord = queueKeyRegistered && candidate.Equals(new Shortcut(shortcut.Modifiers | 4u, shortcut.Key));
            if (wasQueueChord)
            {
                Native.UnregisterHotKey(window.Handle, QueueHotKeyId);
                queueKeyRegistered = queueKeyTried = false;
            }
            try
            {
                if (!Register(candidate, newId)) throw new InvalidOperationException("此组合已被占用或无法注册，请换一个。");
                try { candidate.Save(shortcutPath); }
                catch { Native.UnregisterHotKey(window.Handle, newId); throw; }
            }
            catch { if (wasQueueChord) SyncQueue(); throw; }
            if (hotKeyId != 0) Native.UnregisterHotKey(window.Handle, hotKeyId);
            hotKeyId = newId;
            if (queueKeyRegistered) Native.UnregisterHotKey(window.Handle, QueueHotKeyId);
            queueKeyRegistered = queueKeyTried = false;
            shortcut = candidate;
            UpdateShortcutLabel();
            SyncQueue();
        }

        private void ShowSettings()
        {
            if (settings != null) { settings.Activate(); return; }
            using (var form = new Form { Text = "拾贴设置", Font = SystemFonts.MessageBoxFont,
                AutoScaleMode = AutoScaleMode.Font, ClientSize = new Size(490, 375), MinimumSize = new Size(350, 255),
                Padding = new Padding(10), MinimizeBox = false, MaximizeBox = false,
                ShowInTaskbar = false, StartPosition = history.Visible ? FormStartPosition.CenterParent : FormStartPosition.CenterScreen })
            {
                var tabs = new TabControl { Dock = DockStyle.Fill, AccessibleName = "设置分类" };
                var historyPage = SettingsPage(tabs, "历史与存储");
                var controlsPage = SettingsPage(tabs, "快捷键与粘贴");
                form.Controls.Add(tabs);
                var keys = SettingsSection(controlsPage, hotKeyId == 0 ? "全局快捷键（当前未启用）" : "全局快捷键");
                var ctrl = new CheckBox { Text = "Ctrl", AutoSize = true, Checked = (shortcut.Modifiers & 2) != 0 };
                var alt = new CheckBox { Text = "Alt", AutoSize = true, Checked = (shortcut.Modifiers & 1) != 0 };
                var shift = new CheckBox { Text = "Shift", AutoSize = true, Checked = (shortcut.Modifiers & 4) != 0 };
                var win = new CheckBox { Text = "Win", AutoSize = true, Checked = (shortcut.Modifiers & 8) != 0 };
                var key = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList, Width = 82, AccessibleName = "主键" };
                foreach (Keys item in Shortcut.Choices()) key.Items.Add(new Shortcut.KeyItem(item));
                for (int i = 0; i < key.Items.Count; ++i)
                    if (((Shortcut.KeyItem)key.Items[i]).Key == shortcut.Key) key.SelectedIndex = i;
                var applyKey = new Button { Text = "应用快捷键", AutoSize = true };
                keys.Controls.AddRange(new Control[] { ctrl, alt, shift, win, key, applyKey });
                var daysRow = SettingsSection(historyPage, "历史保留");
                var days = new NumericUpDown { Minimum = 1, Maximum = 3650, Value = store.RetentionDays, AccessibleName = "保留天数", Width = 82 };
                var applyDays = new Button { Text = "应用天数", AutoSize = true };
                daysRow.Controls.AddRange(new Control[] { days, new Label { Text = "天（收藏长期保留）",
                    AutoSize = true, Anchor = AnchorStyles.Left }, applyDays });
                var status = new Label { AutoSize = true, MaximumSize = new Size(420, 0) };
                var capacity = SettingsSection(historyPage, "本地存储");
                var storage = new StorageOptions(store, delegate
                {
                    return MessageBox.Show(form, "应用后会先清理最早的普通记录，继续吗？", "降低容量上限",
                        MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) == DialogResult.OK;
                }, history.RefreshHistory, status);
                capacity.Controls.Add(storage);
                var update = new FormsTimer { Interval = 1000 };
                update.Tick += delegate { storage.RefreshUsage(); };
                form.Disposed += delegate { update.Dispose(); };
                update.Start();
                var paste = SettingsSection(controlsPage, "粘贴方式");
                paste.Controls.Add(history.CreatePasteOption(status));
                paste.SetFlowBreak(paste.Controls[0], true);
                paste.Controls.Add(new Label { Text = "无法自动粘贴时，可在原输入框按 Ctrl+V。", AutoSize = true });
                var footer = new TableLayoutPanel { Dock = DockStyle.Bottom, AutoSize = true, ColumnCount = 2 };
                footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
                footer.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
                status.AccessibleName = "设置状态";
                status.Anchor = AnchorStyles.Left;
                footer.Controls.Add(status);
                form.Controls.Add(footer);
                var close = new Button { Text = "关闭", DialogResult = DialogResult.Cancel, AutoSize = true };
                footer.Controls.Add(close);
                form.CancelButton = close;
                applyKey.Click += delegate
                {
                    uint mods = (ctrl.Checked ? 2u : 0) | (alt.Checked ? 1u : 0) | (shift.Checked ? 4u : 0) | (win.Checked ? 8u : 0);
                    if ((mods & 11) == 0 || key.SelectedItem == null) { status.Text = "至少选择 Ctrl、Alt 或 Win 中的一个，并选择主键。"; return; }
                    try
                    {
                        ApplyShortcut(new Shortcut(mods, ((Shortcut.KeyItem)key.SelectedItem).Key));
                        status.Text = "当前快捷键：" + shortcut;
                    }
                    catch (Exception ex) { status.Text = ex.Message; }
                };
                applyDays.Click += delegate
                {
                    int value = (int)days.Value;
                    if (value < store.RetentionDays && MessageBox.Show(form, "缩短后会立即清理超期的普通记录，继续吗？",
                        "更改保留时间", MessageBoxButtons.OKCancel, MessageBoxIcon.Question,
                        MessageBoxDefaultButton.Button2) != DialogResult.OK) return;
                    try { store.SetRetentionDays(value); history.RefreshHistory(); status.Text = "已保存保留天数。"; }
                    catch (Exception) { status.Text = "无法保存保留设置，请检查存储空间和文件权限。"; }
                };
                settings = form;
                try { if (history.Visible) form.ShowDialog(history); else form.ShowDialog(); }
                finally { settings = null; }
            }
        }

        private static TableLayoutPanel SettingsPage(TabControl tabs, string title)
        {
            var page = new TabPage(title) { AutoScroll = true, Padding = new Padding(6) };
            var layout = new TableLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                Dock = DockStyle.Top, ColumnCount = 1, GrowStyle = TableLayoutPanelGrowStyle.AddRows };
            layout.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            page.Controls.Add(layout);
            tabs.TabPages.Add(page);
            Action fit = delegate
            {
                int width = Math.Max(160, page.ClientSize.Width - page.Padding.Horizontal - SystemInformation.VerticalScrollBarWidth - 12);
                foreach (Control group in layout.Controls)
                    foreach (Control body in group.Controls)
                    {
                        body.MaximumSize = new Size(width, 0);
                        foreach (Control option in body.Controls)
                        {
                            int inner = Math.Max(140, width - 12);
                            if (option is Label || option is StorageOptions) option.MaximumSize = new Size(inner, 0);
                            if (option is StorageOptions)
                                foreach (Control line in option.Controls)
                                    if (line is Label) line.MaximumSize = new Size(Math.Max(130, inner - 8), 0);
                        }
                    }
            };
            page.ClientSizeChanged += delegate { fit(); };
            page.VisibleChanged += delegate { if (page.Visible) fit(); };
            return layout;
        }

        private static FlowLayoutPanel SettingsSection(TableLayoutPanel layout, string title)
        {
            var group = new GroupBox { Text = title, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                Dock = DockStyle.Fill, Padding = new Padding(9, 5, 9, 8), Margin = new Padding(2, 3, 2, 6) };
            var content = new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                Dock = DockStyle.Fill, WrapContents = true, Margin = Padding.Empty };
            group.Controls.Add(content);
            layout.Controls.Add(group);
            return content;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing && !closing)
            {
                closing = true;
                queue.Changed -= SyncQueue;
                if (queueKeyRegistered) Native.UnregisterHotKey(window.Handle, QueueHotKeyId);
                ocrTimer.Dispose();
                ocr.Dispose();
                autoPaste.Dispose();
                retry.Dispose();
                prune.Dispose();
                Native.RemoveClipboardFormatListener(window.Handle);
                if (hotKeyId != 0) Native.UnregisterHotKey(window.Handle, hotKeyId);
                window.DestroyHandle();
                icon.Visible = false;
                icon.Dispose();
                menu.Dispose();
                history.Dispose();
                if (image != null) image.Dispose();
            }
            base.Dispose(disposing);
        }
    }

    internal sealed class Shortcut
    {
        public readonly uint Modifiers;
        public readonly Keys Key;
        public Shortcut(uint modifiers, Keys key) { Modifiers = modifiers; Key = key; }

        public bool Equals(Shortcut other) { return other != null && Modifiers == other.Modifiers && Key == other.Key; }

        private static Keys PhysicalGrave
        {
            get
            {
                uint mapped = Native.MapVirtualKey(0x29, 3); // Scan code of the key immediately left of 1.
                return mapped > 0 && mapped < 255 ? (Keys)mapped : Keys.Oemtilde;
            }
        }

        public static System.Collections.Generic.IEnumerable<Keys> Choices()
        {
            return StandardChoices().Concat(new Keys[] { PhysicalGrave }).Distinct();
        }

        private static System.Collections.Generic.IEnumerable<Keys> StandardChoices()
        {
            for (Keys key = Keys.A; key <= Keys.Z; ++key) yield return key;
            for (Keys key = Keys.D0; key <= Keys.D9; ++key) yield return key;
            for (Keys key = Keys.F1; key <= Keys.F11; ++key) yield return key;
            foreach (Keys key in new Keys[] { Keys.Oemtilde, Keys.OemMinus, Keys.Oemplus, Keys.OemOpenBrackets,
                Keys.OemCloseBrackets, Keys.OemPipe, Keys.OemSemicolon, Keys.OemQuotes, Keys.Oemcomma,
                Keys.OemPeriod, Keys.OemQuestion, Keys.Space, Keys.Home, Keys.End, Keys.Insert })
                yield return key;
        }

        public static Shortcut Read(string path)
        {
            if (File.Exists(path))
            {
                uint mods;
                int vk;
                string[] fields = File.ReadAllText(path).Trim().Split(',');
                if (fields.Length == 2 && UInt32.TryParse(fields[0], out mods) && (mods & ~15u) == 0 && (mods & 11) != 0 &&
                    Int32.TryParse(fields[1], out vk))
                    foreach (Keys key in Choices()) if ((int)key == vk) return new Shortcut(mods, key);
            }
            return new Shortcut(2, PhysicalGrave);
        }

        public void Save(string path)
        {
            string temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllText(temp, Modifiers.ToString(CultureInfo.InvariantCulture) + "," + ((int)Key).ToString(CultureInfo.InvariantCulture));
                if (File.Exists(path)) File.Replace(temp, path, null); else File.Move(temp, path);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }

        public override string ToString()
        {
            return ((Modifiers & 2) != 0 ? "Ctrl+" : "") + ((Modifiers & 1) != 0 ? "Alt+" : "") +
                   ((Modifiers & 4) != 0 ? "Shift+" : "") + ((Modifiers & 8) != 0 ? "Win+" : "") + new KeyItem(Key);
        }

        internal sealed class KeyItem
        {
            public readonly Keys Key;
            public KeyItem(Keys key) { Key = key; }
            public override string ToString()
            {
                if (Key >= Keys.D0 && Key <= Keys.D9) return ((int)(Key - Keys.D0)).ToString(CultureInfo.InvariantCulture);
                uint scan = Native.MapVirtualKey((uint)Key, 0);
                var buffer = new System.Text.StringBuilder(64);
                return scan != 0 && Native.GetKeyNameText((int)(scan << 16), buffer, buffer.Capacity) != 0
                    ? buffer.ToString() : Key.ToString();
            }
        }
    }

    internal sealed class Listener : NativeWindow
    {
        private readonly Action changed;
        private readonly Action<int> hotKey;
        public Listener(Action changed, Action<int> hotKey)
        {
            this.changed = changed;
            this.hotKey = hotKey;
            CreateHandle(new CreateParams { Caption = "ClipboardShelf.Listener", Parent = new IntPtr(-3) });
        }
        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x031D) changed(); // WM_CLIPBOARDUPDATE
            else if (m.Msg == 0x0312) hotKey(m.WParam.ToInt32()); // WM_HOTKEY
            else base.WndProc(ref m);
        }
    }

    internal static class ClipboardReader
    {
        internal const string OwnFormat = "ClipboardShelf.RestoredText";
        private static readonly uint[] excluded = Formats(OwnFormat, "ExcludeClipboardContentFromMonitorProcessing",
            "Clipboard Viewer Ignore", "application/x-kde-passwordManagerHint");
        private static readonly uint[] virtualFiles = Formats("FileGroupDescriptor", "FileGroupDescriptorW");
        private static readonly uint historyAllowed = Native.RegisterClipboardFormat("CanIncludeInClipboardHistory");

        private static uint[] Formats(params string[] names)
        {
            return Array.ConvertAll(names, delegate(string name) { return Native.RegisterClipboardFormat(name); });
        }

        private static bool Disallowed(uint format)
        {
            if (!Native.IsClipboardFormatAvailable(format)) return false;
            IntPtr data = Native.GetClipboardData(format);
            if (data == IntPtr.Zero || Native.GlobalSize(data).ToUInt64() < 4) return true;
            IntPtr pointer = Native.GlobalLock(data);
            if (pointer == IntPtr.Zero) return true;
            try { return Marshal.ReadInt32(pointer) == 0; }
            finally { Native.GlobalUnlock(data); }
        }

        internal static uint ConfirmedWrite(IntPtr owner, byte[] nonce)
        {
            // Prove ownership of this exact write under the clipboard lock, including any later
            // sequence change caused by delayed rendering. Never read the text to verify equality.
            if (!Native.OpenClipboard(owner)) return 0;
            try
            {
                uint format = Native.RegisterClipboardFormat(OwnFormat);
                IntPtr data = Native.GetClipboardData(format);
                if (data == IntPtr.Zero || Native.GlobalSize(data).ToUInt64() < (ulong)nonce.Length) return 0;
                IntPtr pointer = Native.GlobalLock(data);
                if (pointer == IntPtr.Zero) return 0;
                try
                {
                    for (int i = 0; i < nonce.Length; ++i)
                        if (Marshal.ReadByte(pointer, i) != nonce[i]) return 0;
                    return Native.GetClipboardSequenceNumber();
                }
                finally { Native.GlobalUnlock(data); }
            }
            finally { Native.CloseClipboard(); }
        }

        internal static bool TryRead(IntPtr owner, uint lastSequence, out uint sequence, out string text)
        {
            CapturedItem item;
            bool read = TryReadItem(owner,lastSequence,out sequence,out item);
            text = item == null ? null : item.Text;
            return read;
        }

        internal static bool TryReadItem(IntPtr owner, uint lastSequence, out uint sequence, out CapturedItem item)
        {
            sequence = lastSequence;
            item = null;
            uint expected = 0;
            int cursor = 0;
            while (true)
            {
                Func<byte[]> image = null;
                if (!Native.OpenClipboard(owner)) return false;
                try
                {
                    uint before = Native.GetClipboardSequenceNumber();
                    if (before == lastSequence) return true;
                    if (cursor > 0 && before != expected) return false;
                    expected = before;
                    if (!Disallowed(historyAllowed) && !Array.Exists(excluded,Native.IsClipboardFormatAvailable))
                    {
                        if (Native.IsClipboardFormatAvailable(15))
                        {
                            string[] paths = MediaClipboard.ReadPaths(Native.GetClipboardData(15));
                            if (paths != null) item = new CapturedItem { Paths = paths };
                        }
                        else if (!Array.Exists(virtualFiles,Native.IsClipboardFormatAvailable))
                        {
                            if (MediaClipboard.IsImageOffered()) image = MediaClipboard.NextOpenImage(ref cursor);
                            else if (!Native.IsClipboardFormatAvailable(3) && !Native.IsClipboardFormatAvailable(14) &&
                                     Native.IsClipboardFormatAvailable(13))
                            {
                                IntPtr data = Native.GetClipboardData(13);
                                if (data == IntPtr.Zero) return false;
                                ulong chars = Native.GlobalSize(data).ToUInt64() / 2;
                                if (chars > 0 && chars <= Int32.MaxValue)
                                {
                                    IntPtr pointer = Native.GlobalLock(data);
                                    if (pointer == IntPtr.Zero) return false;
                                    try
                                    {
                                        string buffer = Marshal.PtrToStringUni(pointer,(int)chars);
                                        int end = buffer.IndexOf('\0');
                                        if (end != 0) item = new CapturedItem { Text = end < 0 ? buffer : buffer.Substring(0,end) };
                                    }
                                    finally { Native.GlobalUnlock(data); }
                                }
                            }
                        }
                    }
                    if (Native.GetClipboardSequenceNumber() != before) { item = null; return false; }
                }
                finally { Native.CloseClipboard(); }
                if (image != null)
                {
                    byte[] png = image();
                    if (Native.GetClipboardSequenceNumber() != expected) return false;
                    if (png == null) continue; // Try another native format from the same revision.
                    item = new CapturedItem { Png = png };
                }
                sequence = expected;
                return true;
            }
        }
    }

    internal static class Native
    {
        [DllImport("user32.dll", SetLastError = true)] internal static extern bool AddClipboardFormatListener(IntPtr window);
        [DllImport("user32.dll")] internal static extern bool RemoveClipboardFormatListener(IntPtr window);
        [DllImport("user32.dll")] internal static extern uint GetClipboardSequenceNumber();
        [DllImport("user32.dll")] internal static extern bool OpenClipboard(IntPtr owner);
        [DllImport("user32.dll")] internal static extern bool CloseClipboard();
        [DllImport("user32.dll")] internal static extern bool IsClipboardFormatAvailable(uint format);
        [DllImport("user32.dll")] internal static extern IntPtr GetClipboardData(uint format);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] internal static extern uint RegisterClipboardFormat(string name);
        [DllImport("kernel32.dll")] internal static extern UIntPtr GlobalSize(IntPtr handle);
        [DllImport("kernel32.dll")] internal static extern IntPtr GlobalLock(IntPtr handle);
        [DllImport("kernel32.dll")] internal static extern bool GlobalUnlock(IntPtr handle);
        [DllImport("user32.dll")] internal static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
        [DllImport("user32.dll")] internal static extern bool UnregisterHotKey(IntPtr window, int id);
        [DllImport("user32.dll")] internal static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] internal static extern bool SetForegroundWindow(IntPtr window);
        [DllImport("user32.dll")] internal static extern bool IsWindow(IntPtr window);
        [DllImport("user32.dll")] internal static extern uint GetWindowThreadProcessId(IntPtr window, out uint id);
        [DllImport("kernel32.dll")] internal static extern uint GetCurrentProcessId();
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] internal static extern uint MapVirtualKey(uint code, uint mapType);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] internal static extern int GetKeyNameText(int code, System.Text.StringBuilder name, int length);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, System.Text.StringBuilder name, int length);

        internal static bool IsTaskbar(IntPtr window)
        {
            var name = new System.Text.StringBuilder(80);
            GetClassName(window, name, name.Capacity);
            return name.ToString() == "Shell_TrayWnd" || name.ToString() == "Shell_SecondaryTrayWnd";
        }
    }
}
