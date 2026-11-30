using System;
using System.IO;
using System.Drawing;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal static class WindowCheck
    {
        private static volatile string stage = "启动 WinForms";

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr SendMessage(IntPtr handle, int message, IntPtr wParam, IntPtr lParam);

        [STAThread]
        private static int Main()
        {
            if (!Environment.UserInteractive)
            {
                Console.Error.WriteLine("WindowCheck requires an interactive Windows desktop.");
                return 2;
            }
            string temp = Path.Combine(Path.GetTempPath(), "ClipboardShelf-WindowCheck-" + Guid.NewGuid().ToString("N"));
            using (var watchdog = new System.Threading.Timer(delegate
            {
                Console.Error.WriteLine("WindowCheck timed out (30s) during " + stage + ". Verify an interactive desktop is available.");
                Environment.Exit(2);
            }, null, 30000, System.Threading.Timeout.Infinite))
            {
                try
                {
                    Application.EnableVisualStyles();
                    Application.SetCompatibleTextRenderingDefault(false);
                    DateTime clock = DateTime.Today.AddDays(-1).AddHours(12).ToUniversalTime();
                    var store = new HistoryStore(temp, delegate { return clock; });
                    store.Add("https://example.org/yesterday");
                    clock = DateTime.Today.AddHours(12).ToUniversalTime();
                    const string sample = "标题\r\nBeta 在前，最后是 ALPHA。";
                    store.Add(sample);
                    store.Add("another plain entry");
                    string copied = null;
                    int settingsCount = 0, changes = 0, takes = 0;
                    bool enabled = false, modeAtTake = false, acceptChanges = true;
                    using (var panel = new HistoryWindow(store, delegate(string value)
                    {
                        copied = value;
                        modeAtTake = enabled;
                        takes++;
                    }, delegate { settingsCount++; }))
                    {
                        panel.ConfigureAutoPaste(delegate { return enabled; }, delegate(bool value)
                        {
                            changes++;
                            if (!acceptChanges) throw new IOException("合成设置写入失败");
                            enabled = value;
                        });
                        panel.ShowHistory();
                        Application.DoEvents();
                        var search = Find<TextBox>(panel, c => c.AccessibleName == "搜索内容或收藏名称");
                        var list = Find<ListView>(panel, c => true);
                        var scope = Find<ComboBox>(panel, c => c.AccessibleName == "记录范围");
                        var period = Find<ComboBox>(panel, c => c.AccessibleName == "复制日期");
                        var kind = Find<ComboBox>(panel, c => c.AccessibleName == "内容类型");
                        Check(panel.Visible && list.VirtualListSize == 3, "startup result count");

                        stage = "测试自动粘贴开关";
                        var mode = Find<CheckBox>(panel, c => c.Text == "取用后粘贴到原输入框");
                        var button = Find<Button>(panel, c => c.Text == "复制所选");
                        var hint = Find<Label>(panel, c => c.AccessibleName == "粘贴提示");
                        var status = Find<Label>(panel, c => c.AccessibleName == "操作状态");
                        Check(mode.Visible && !mode.Checked && changes == 0, "initialize without changing preference");
                        mode.Checked = true;
                        Check(enabled && changes == 1 && button.Text == "粘贴所选" && status.Text.Contains("回车粘贴"),
                            "enable callback and visible action");
                        mode.Checked = false;
                        acceptChanges = false;
                        mode.Checked = true;
                        Check(!enabled && !mode.Checked && button.Text == "复制所选" && hint.Text.Contains("写入失败"),
                            "preference failure restores checkbox and action");
                        acceptChanges = true;

                        stage = "测试收藏与组合筛选";
                        period.SelectedItem = "昨天";
                        kind.SelectedItem = "链接";
                        Check(list.VirtualListSize == 1 && list.Items[0].Text.Contains("yesterday"), "yesterday and URL filters");
                        period.SelectedItem = "今天";
                        Check(list.VirtualListSize == 0, "date filter excludes yesterday");
                        kind.SelectedItem = "文本";
                        search.Text = "alpha　标题";
                        Check(list.VirtualListSize == 1, "all whitespace-separated terms required");
                        Find<Button>(panel, b => b.Text == "收藏").PerformClick();
                        scope.SelectedItem = "收藏夹";
                        Check(list.VirtualListSize == 1 && store.Search("标题", null, null, true, 1).Count == 1, "starred view");
                        Find<Button>(panel, b => b.Text == "设置…").PerformClick();
                        Check(settingsCount == 1, "settings callback");

                        stage = "测试搜索框 Tab 和列表空格";
                        search.Text = "aLpHa　beta";
                        Check(search.Focus(), "search focus: a desktop is required");
                        Key(search, Keys.Tab);
                        Check(list.Focused && list.SelectedIndices.Count == 1, "Tab focuses selected result");

                        Exception previewError = null;
                        bool foundPreview = false;
                        using (var timer = new System.Windows.Forms.Timer { Interval = 50 })
                        {
                            timer.Tick += delegate
                            {
                                Form dialog = null;
                                foreach (Form open in Application.OpenForms)
                                {
                                    if (open.Text == "全文预览") { dialog = open; break; }
                                }
                                if (dialog == null) return;
                                timer.Stop();
                                foundPreview = true;
                                try
                                {
                                    var box = Find<RichTextBox>(dialog, c => true);
                                    Check(box.ReadOnly && box.Text.Contains("最后是 ALPHA。"), "read-only full text");
                                    Check(box.SelectedText == "Beta", "first match by document position");
                                    int later = box.Text.IndexOf("ALPHA", StringComparison.Ordinal);
                                    box.Select(later, 5);
                                    Check(box.SelectionBackColor.ToArgb() != box.BackColor.ToArgb(), "second term highlighted");
                                    Key(box, Keys.Escape);
                                    Check(dialog.DialogResult == DialogResult.Cancel || !dialog.Visible, "Escape closes preview");
                                }
                                catch (Exception ex) { previewError = ex; }
                                finally { if (dialog.Visible && !dialog.IsDisposed) dialog.Close(); }
                            };
                            timer.Start();
                            Key(list, Keys.Space);
                            timer.Stop();
                        }
                        if (previewError != null) throw previewError;
                        Check(foundPreview && copied == null, "Space opens preview without choosing");
                        stage = "测试取用";
                        Key(list, Keys.Enter);
                        Check(!panel.Visible && takes == 1 && !modeAtTake && copied == sample,
                            "Enter takes the exact original text in copy mode");
                        const string fallback = "已复制，可手动按 Ctrl+V。";
                        panel.ShowPasteHint(fallback);
                        Check(!panel.Visible, "fallback keeps target app in front");
                        enabled = true; // Simulate the preference already saved on disk.
                        panel.ShowHistory();
                        Check(mode.Checked && button.Text == "粘贴所选" && hint.Text == fallback && changes == 3,
                            "honor saved mode and show pending fallback on next open");
                        panel.RefreshHistory();
                        Check(hint.Text == fallback && list.SelectedIndices.Count == 1, "refresh preserves fallback and selection");
                        button.PerformClick();
                        Check(!panel.Visible && takes == 2 && modeAtTake && copied == sample, "button takes selection in paste mode");
                        panel.ShowHistory();
                        Check(hint.Text != fallback, "show pending fallback once");
                        Find<Button>(panel, b => b.Text == "取消收藏").PerformClick();
                        Check(list.VirtualListSize == 0, "unstar removes result from favorites");
                        scope.SelectedItem = "全部记录";
                        Check(list.VirtualListSize == 2, "two visible rows for double click");
                        Rectangle bounds = list.GetItemRect(1);
                        Point point = new Point(bounds.Left + 8, bounds.Top + bounds.Height / 2);
                        Check(list.HitTest(point).Item != null && list.HitTest(point).Item.Index == 1, "hit actual second list row");
                        string target = list.Items[1].Text;
                        typeof(Control).GetMethod("OnMouseDoubleClick", BindingFlags.NonPublic | BindingFlags.Instance)
                            .Invoke(list, new object[] { new MouseEventArgs(MouseButtons.Left, 2, point.X, point.Y, 0) });
                        Check(!panel.Visible && takes == 3 && modeAtTake && (copied == "another plain entry" ?
                            target == copied : copied == sample && target.Contains("最后是 ALPHA。")), "double click takes hit row in paste mode");
                    }
                    Console.WriteLine("WindowCheck passed.");
                    return 0;
                }
                catch (Exception ex)
                {
                    Console.Error.WriteLine("WindowCheck failed during " + stage + ": " + ex);
                    return 1;
                }
                finally { if (Directory.Exists(temp)) Directory.Delete(temp, true); }
            }
        }

        // Preprocess like the WinForms message loop; direct unhandled keys only to this test control.
        private static void Key(Control control, Keys key)
        {
            const int keyDown = 0x0100;
            Message message = Message.Create(control.Handle, keyDown, (IntPtr)(int)key, (IntPtr)1);
            if (!control.PreProcessMessage(ref message))
                SendMessage(control.Handle, keyDown, message.WParam, message.LParam);
        }

        private static T Find<T>(Control root, Predicate<T> predicate) where T : Control
        {
            T match = TryFind(root, predicate);
            if (match == null) throw new InvalidOperationException("Control not found: " + typeof(T).Name);
            return match;
        }

        private static T TryFind<T>(Control root, Predicate<T> predicate) where T : Control
        {
            T candidate = root as T;
            if (candidate != null && predicate(candidate)) return candidate;
            foreach (Control child in root.Controls)
            {
                T match = TryFind(child, predicate);
                if (match != null) return match;
            }
            return null;
        }

        private static void Check(bool condition, string detail)
        {
            if (!condition) throw new InvalidOperationException(detail);
        }
    }
}
