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
                    Clip copied = null;
                    int settingsCount = 0, changes = 0, takes = 0;
                    bool enabled = false, modeAtTake = false, acceptChanges = true;
                    using (var panel = new HistoryWindow(store, delegate(Clip value)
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
                        Check(list.OwnerDraw && list.GetItemRect(0).Height >= list.Font.Height * 2,
                            "native row has room for title and excerpt");
                        CheckCompactLayout(panel, list, search);

                        stage = "测试自动粘贴开关";
                        var button = Find<Button>(panel, c => c.Text == "复制所选");
                        var hint = Find<Label>(panel, c => c.AccessibleName == "粘贴提示");
                        var status = Find<Label>(panel, c => c.AccessibleName == "操作状态");
                        using (var feedback = new Label())
                        using (var mode = panel.CreatePasteOption(feedback))
                        {
                            Check(!mode.Checked && changes == 0, "initialize without changing preference");
                            mode.Checked = true;
                            Check(enabled && changes == 1 && button.Text == "粘贴所选" && status.Text.Contains("回车粘贴"),
                                "enable callback and visible action");
                            mode.Checked = false;
                            acceptChanges = false;
                            mode.Checked = true;
                            Check(!enabled && !mode.Checked && button.Text == "复制所选" && feedback.Text.Contains("写入失败"),
                                "preference failure restores checkbox and action");
                            acceptChanges = true;
                        }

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

                        InspectPreview(list, "全文预览", delegate(Form dialog)
                        {
                            var box = Find<RichTextBox>(dialog, c => true);
                            Check(box.ReadOnly && box.Text.Contains("最后是 ALPHA。"), "read-only full text");
                            Check(box.SelectedText == "Beta", "first match by document position");
                            int later = box.Text.IndexOf("ALPHA", StringComparison.Ordinal);
                            box.Select(later, 5);
                            Check(box.SelectionBackColor.ToArgb() != box.BackColor.ToArgb(), "second term highlighted");
                        }, Keys.Escape);
                        Check(copied == null, "Space opens preview without choosing");
                        stage = "测试取用";
                        Key(list, Keys.Enter);
                        Check(!panel.Visible && takes == 1 && !modeAtTake && copied.Text == sample,
                            "Enter takes the exact original text in copy mode");
                        const string fallback = "已复制，可手动按 Ctrl+V。";
                        panel.ShowPasteHint(fallback);
                        Check(!panel.Visible, "fallback keeps target app in front");
                        enabled = true; // Simulate the preference already saved on disk.
                        panel.ShowHistory();
                        Check(button.Text == "粘贴所选" && hint.Text == fallback && changes == 3,
                            "honor saved mode and show pending fallback on next open");
                        panel.RefreshHistory();
                        Check(hint.Text == fallback && list.SelectedIndices.Count == 1, "refresh preserves fallback and selection");
                        button.PerformClick();
                        Check(!panel.Visible && takes == 2 && modeAtTake && copied.Text == sample, "button takes selection in paste mode");
                        panel.ShowHistory();
                        Check(hint.Text != fallback, "show pending fallback once");
                        Find<Button>(panel, b => b.Text == "取消收藏").PerformClick();
                        Check(list.VirtualListSize == 0, "unstar removes result from favorites");
                        scope.SelectedItem = "全部记录";
                        Check(list.VirtualListSize == 2, "two visible rows for double click");
                        string target = store.Search("", DateTime.Today, DateTime.Today.AddDays(1), false, 1)[1].Text;
                        DoubleClickRow(list, 1);
                        Check(!panel.Visible && takes == 3 && modeAtTake && copied.Text == target, "double click takes hit row in paste mode");

                        stage = "测试搜索结果快捷编号";
                        // A match past the title must also be exposed to assistive technology.
                        string longText = "短标题。\r\n" + new string('甲', 280) + "。资料匹配就在这里。";
                        store.Add(longText);
                        panel.ShowHistory();
                        search.Text = "资料匹配";
                        Check(list.VirtualListSize == 1 && list.Items[0].Text.Contains("资料匹配"), "query-centered accessible snippet");
                        Clip named = store.Search("资料匹配", null, null, false, 0)[0];
                        store.SetFavorite(named.Id, true, "个人标签");
                        search.Text = "个人标签";
                        var namedRow = (ResultRow)list.Items[0].Tag;
                        Check(namedRow.TitleMatches.Count != 0 && list.Items[0].Text.Contains("个人标签"), "favorite-name-only hit");
                        for (int i = 0; i < 11; i++)
                        {
                            clock = clock.AddSeconds(1);
                            store.Add("数字组 " + i);
                        }
                        search.Text = "数字组";
                        var matches = store.Search(search.Text, DateTime.Today, DateTime.Today.AddDays(1), false, 1);
                        Check(matches.Count == 11 && list.VirtualListSize == 11 && search.Focus(), "filtered search focus");
                        Key(search, Keys.Down);
                        Check(search.Focused && list.SelectedIndices[0] == 1, "Down selects next result while keeping search focus");
                        Key(search, Keys.Up);
                        Check(search.Focused && list.SelectedIndices[0] == 0, "Up selects previous result while keeping search focus");
                        Command(panel, Keys.Control | Keys.D2, true);
                        Command(panel, Keys.Control | Keys.Shift | Keys.D2, false);
                        SendMessage(search.Handle, 0x010D, IntPtr.Zero, IntPtr.Zero); // WM_IME_STARTCOMPOSITION
                        Command(panel, Keys.Control | Keys.D2, false);
                        SendMessage(search.Handle, 0x010E, IntPtr.Zero, IntPtr.Zero);
                        Check(takes == 3 && panel.Visible, "repeat, extra modifiers and IME leave selection untouched");
                        SendMessage(search.Handle, 0x0102, (IntPtr)'5', IntPtr.Zero); // WM_CHAR
                        Check(takes == 3 && search.Text.Contains("5"), "ordinary digits edit query");
                        search.Text = "数字组";
                        Check(Command(panel, Keys.Control | Keys.D9, false) && takes == 4 && copied.Text == matches[8].Text
                            && modeAtTake && !panel.Visible, "Ctrl+9 takes ninth filtered result through paste callback");
                        enabled = false;
                        panel.ShowHistory();
                        search.Text = "数字组";
                        Check(search.Focus(), "copy mode search focus");
                        Key(search, Keys.Tab);
                        list.SelectedIndices.Clear();
                        list.SelectedIndices.Add(10);
                        list.EnsureVisible(10);
                        Check(Command(panel, Keys.Control | Keys.D1, false) && takes == 5 && copied.Text == matches[0].Text
                            && !modeAtTake, "Ctrl+1 from list uses same selection path in copy mode");
                        panel.ShowHistory();
                        search.Text = "个人标签";
                        Check(search.Focus(), "single result search focus");
                        Command(panel, Keys.Control | Keys.D2, false);
                        Check(takes == 5 && panel.Visible, "unavailable shortcut does not choose another row");

                        stage = "测试图片筛选与预览";
                        using (var bitmap = new Bitmap(7, 4))
                        using (var bytes = new MemoryStream())
                        {
                            bitmap.SetPixel(3, 2, Color.Crimson);
                            bitmap.Save(bytes, System.Drawing.Imaging.ImageFormat.Png);
                            store.AddImage(bytes.ToArray());
                        }
                        string folder = Path.Combine(temp, "仅用于测试的目录");
                        string[] paths = new string[] { Path.Combine(folder, "设计草稿.txt"), Path.Combine(folder, "第二张图.png") };
                        store.AddFiles(paths); // File references only. The paths deliberately do not exist.
                        search.Clear();
                        enabled = true;
                        kind.SelectedItem = "图片";
                        Check(list.VirtualListSize == 1 && list.Items[0].Text.Contains("7 × 4") &&
                            list.Items[0].Text.Contains("PNG"), "image row contains dimensions and format");
                        Check(button.Text == "复制所选" && status.Text.Contains("Ctrl+V"), "image explains the manual paste path");
                        InspectPreview(list, "图片预览", delegate(Form dialog)
                        {
                            var picture = Find<PictureBox>(dialog, c => c.AccessibleName == "剪贴板图片");
                            Check(picture.Image.Width == 7 && picture.Image.Height == 4 &&
                                picture.SizeMode == PictureBoxSizeMode.Zoom, "native picture shows stored dimensions");
                            using (var rendered = new Bitmap(picture.Image))
                                Check(rendered.GetPixel(3, 2).ToArgb() == Color.Crimson.ToArgb(), "PNG pixel preserved in preview");
                        }, Keys.Escape);
                        Check(takes == 5 && panel.Visible && list.Focused, "image preview restores focus without taking");
                        DoubleClickRow(list, 0);
                        Check(takes == 6 && !panel.Visible && copied.Kind == 3 && copied.ImageWidth == 7,
                            "double click takes the native image record");

                        stage = "测试文件引用筛选、预览与取用";
                        panel.ShowHistory();
                        kind.SelectedItem = "文件";
                        Check(list.VirtualListSize == 1 && list.Items[0].Text.Contains("设计草稿.txt") &&
                            list.Items[0].Text.Contains("第二张图.png") && list.Items[0].Text.Contains("2 项"),
                            "file group row describes names and count");
                        search.Text = "第二张图";
                        Check(list.VirtualListSize == 1 && ((ResultRow)list.Items[0].Tag).SnippetMatches.Count > 0,
                            "query highlights a subsequent file path");
                        InspectPreview(list, "文件列表", delegate(Form dialog)
                        {
                            var files = Find<ListView>(dialog, c => c.AccessibleName == "记录中的文件路径");
                            Check(files.VirtualListSize == 2 && files.Items[0].Text == "设计草稿.txt" &&
                                files.Items[1].SubItems[1].Text == paths[1], "file preview preserves ordered names and original paths");
                        }, Keys.Space);
                        Check(takes == 6 && panel.Visible && list.Focused, "file preview closes without opening or taking");
                        Check(Command(panel, Keys.Control | Keys.D1, false) && takes == 7 && copied.Kind == 4 &&
                            copied.FilePaths[1] == paths[1], "number shortcut takes original file references");
                        panel.ShowHistory();
                        button.PerformClick();
                        Check(takes == 8 && !panel.Visible && copied.FileCount == 2, "copy button takes native file group");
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

        private static void DoubleClickRow(ListView list, int index)
        {
            Rectangle bounds = list.GetItemRect(index);
            Point point = new Point(bounds.Left + 8, bounds.Top + bounds.Height / 2);
            ListViewItem hit = list.HitTest(point).Item;
            Check(hit != null && hit.Index == index, "double click hits intended row");
            typeof(Control).GetMethod("OnMouseDoubleClick", BindingFlags.NonPublic | BindingFlags.Instance)
                .Invoke(list, new object[] { new MouseEventArgs(MouseButtons.Left, 2, point.X, point.Y, 0) });
        }

        private static void InspectPreview(ListView list, string caption, Action<Form> inspect, Keys dismiss)
        {
            bool found = false;
            Exception failure = null;
            using (var timer = new System.Windows.Forms.Timer { Interval = 50 })
            {
                timer.Tick += delegate
                {
                    Form dialog = null;
                    foreach (Form open in Application.OpenForms)
                        if (open.Text == caption) { dialog = open; break; }
                    if (dialog == null) return;
                    timer.Stop();
                    found = true;
                    try
                    {
                        inspect(dialog);
                        Key(dialog.ActiveControl ?? dialog, dismiss);
                        Check(dialog.DialogResult == DialogResult.Cancel || !dialog.Visible, "preview dismissal key");
                    }
                    catch (Exception ex) { failure = ex; }
                    finally { if (dialog.Visible && !dialog.IsDisposed) dialog.Close(); }
                };
                timer.Start();
                list.Focus();
                Key(list, Keys.Space);
            }
            if (failure != null) throw failure;
            Check(found, "Space opens " + caption);
        }

        private static void CheckCompactLayout(Form panel, ListView list, TextBox search)
        {
            Size originalSize = panel.Size;
            Font originalFont = panel.Font;
            int originalRowHeight = list.GetItemRect(0).Height;
            using (var large = new Font(originalFont.FontFamily, originalFont.SizeInPoints * 1.5f))
            {
                try
                {
                    panel.Font = large;
                    panel.Size = panel.MinimumSize;
                    panel.PerformLayout();
                    Application.DoEvents();
                    int height = list.GetItemRect(0).Height;
                    Check(height > originalRowHeight && height >= list.Font.Height * 2, "large-font title and snippet fit native row");
                    Check(list.ClientSize.Height >= height && search.ClientSize.Width > list.Font.Height * 4,
                        "search and at least one full result fit compact window");
                }
                finally
                {
                    panel.Font = originalFont;
                    panel.Size = originalSize;
                    panel.PerformLayout();
                }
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

        // Supply modifier flags to the form command route without synthesizing input on the desktop.
        private static bool Command(Form form, Keys chord, bool repeat)
        {
            Message message = Message.Create(form.Handle, 0x0100, (IntPtr)(int)(chord & Keys.KeyCode),
                new IntPtr(repeat ? (1 << 30) | 1 : 1));
            MethodInfo handler = form.GetType().GetMethod("ProcessCmdKey", BindingFlags.NonPublic | BindingFlags.Instance);
            return (bool)handler.Invoke(form, new object[] { message, chord });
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
