using System;
using System.IO;
using System.Drawing;
using System.Diagnostics;
using System.Linq;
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
                    CheckThumbnails(Path.Combine(temp, "inline-thumbnails"));
                    CheckOcrAndCapacity(Path.Combine(temp, "ocr-and-capacity"));
                    CheckQueuePanel(Path.Combine(temp, "queue-panel"));
                    CheckLiveOrder(Path.Combine(temp, "live-order"));
                    CheckPaging(Path.Combine(temp, "paging"));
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

        private static string RowTitle(ListView list, int index) { return ((ResultRow)list.Items[index].Tag).Title; }

        private static void CheckPaging(string directory)
        {
            stage = "验证分页、全库搜索、收起与回到顶部";
            DateTime clock = DateTime.Today.AddHours(8).ToUniversalTime();
            var store = new HistoryStore(directory, delegate { return clock; });
            for (int i = 0; i < 169; i++)
            {
                string text = "分页样例 " + i.ToString("D3");
                if (i < 80) text += " 恰好八十";
                Clip sample = store.Add(text);
                if (i < 20) store.SetFavorite(sample.Id, true, null);
            }
            using (var panel = new HistoryWindow(store, delegate { }, delegate { }))
            {
                panel.ShowHistory();
                var list = Find<ListView>(panel, c => c.AccessibleName == "剪贴板历史记录");
                var search = Find<TextBox>(panel, c => c.AccessibleName == "搜索内容或收藏名称");
                var kind = Find<ComboBox>(panel, c => c.AccessibleName == "内容类型");
                var period = Find<ComboBox>(panel, c => c.AccessibleName == "复制日期");
                var scope = Find<ComboBox>(panel, c => c.AccessibleName == "记录范围");
                var more = Find<Button>(panel, c => c.AccessibleName == "显示更多");
                var collapse = Find<Button>(panel, c => c.AccessibleName == "收起");
                var top = Find<Button>(panel, c => c.AccessibleName == "回到顶部");
                kind.SelectedItem = "文本";
                period.SelectedItem = "今天";
                search.Text = "分页样例";
                Check(list.VirtualListSize == 80 && more.Visible && !collapse.Visible && !top.Visible,
                    "starts with a full page and only the more action");
                more.PerformClick();
                Check(list.VirtualListSize == 160 && more.Visible && collapse.Visible && top.Visible &&
                    list.SelectedIndices[0] == 80 && list.GetItemRect(80).IntersectsWith(list.ClientRectangle),
                    "more reveals the first new record on the second page");
                panel.RefreshHistory();
                Check(list.VirtualListSize == 160 && list.SelectedIndices[0] == 80, "refresh retains expanded page depth");
                more.PerformClick();
                Check(list.VirtualListSize == 169 && !more.Visible && collapse.Visible && list.SelectedIndices[0] == 160,
                    "last partial page retains collapse");
                top.PerformClick();
                Check(list.VirtualListSize == 169 && list.TopItem.Index == 0 && list.SelectedIndices[0] == 0 &&
                    !top.Visible && collapse.Visible && list.Focused && search.Text == "分页样例" &&
                    (string)kind.SelectedItem == "文本" && (string)period.SelectedItem == "今天",
                    "back to top retains expanded results and active search, type and date");
                SendMessage(list.Handle, 0x0115, new IntPtr(3), IntPtr.Zero); // WM_VSCROLL, SB_PAGEDOWN
                Check(list.TopItem.Index > 0 && top.Visible, "scrollbar movement reveals back to top");
                collapse.PerformClick();
                Check(list.VirtualListSize == 80 && more.Visible && !collapse.Visible && !top.Visible &&
                    list.TopItem.Index == 0 && list.SelectedIndices[0] == 0 && list.Focused,
                    "collapse returns focus and selection to the first record of one page");
                more.PerformClick();
                search.Text = "恰好八十";
                Check(list.VirtualListSize == 80 && !more.Visible && !collapse.Visible && !top.Visible,
                    "exactly one full page has no extra page; changing search resets expansion");
                search.Text = "分页样例 000";
                Check(list.VirtualListSize == 1 && RowTitle(list, 0).Contains("000"),
                    "a record beyond the first two unfiltered pages is searchable");
                search.Text = "分页样例";
                scope.SelectedItem = "收藏夹";
                list.EnsureVisible(19);
                Check(top.Visible && list.VirtualListSize == 20, "scrolling a single page of favorites reveals the arrow");
                top.PerformClick();
                Check((string)scope.SelectedItem == "收藏夹" && list.VirtualListSize == 20 && !top.Visible &&
                    list.SelectedIndices[0] == 0 && RowTitle(list, 0).Contains("019"),
                    "back to top preserves the favorites view");
            }
        }

        private static void CheckLiveOrder(string directory)
        {
            stage = "验证最新复制和主动浏览时的刷新";
            DateTime clock = DateTime.UtcNow;
            var store = new HistoryStore(directory, delegate { return clock; });
            Clip star = store.Add("收藏原文");
            store.SetFavorite(star.Id, true, "样例收藏");
            for (int i = 0; i < 38; i++) store.Add("样例 " + i);
            using (var panel = new HistoryWindow(store, delegate { }, delegate { }))
            {
                panel.ShowHistory();
                var list = Find<ListView>(panel, c => c.AccessibleName == "剪贴板历史记录");
                var scope = Find<ComboBox>(panel, c => c.AccessibleName == "记录范围");
                Check(RowTitle(list, 0) == "样例 37" && list.SelectedIndices[0] == 0, "opening selects most recent over favorites");
                store.Add("样例 15");
                panel.RefreshAfterCopy();
                Check(RowTitle(list, 0) == "样例 15" && list.SelectedIndices[0] == 0, "top selection follows external recopy");
                list.SelectedIndices.Clear();
                list.SelectedIndices.Add(27);
                list.EnsureVisible(27);
                string selected = RowTitle(list, 27);
                int before = list.TopItem.Index;
                Check(before > 0, "test browses a scrolled viewport");
                string anchor = RowTitle(list, before);
                store.Add("插入首行");
                panel.RefreshAfterCopy();
                Check(RowTitle(list, 0) == "插入首行" && RowTitle(list, list.SelectedIndices[0]) == selected &&
                    RowTitle(list, list.TopItem.Index) == anchor, "insertion preserves the reader's item and viewport");
                store.Add(anchor);
                panel.RefreshAfterCopy();
                Check(list.TopItem.Index > 0 && RowTitle(list, list.SelectedIndices[0]) == selected,
                    "recopying the viewport anchor itself does not pull readers to the head");
                scope.SelectedItem = "收藏夹";
                store.Add("另一新条");
                panel.RefreshAfterCopy();
                Check(list.VirtualListSize == 1 && RowTitle(list, 0) == "样例收藏", "fresh captures respect active filters");
                scope.SelectedItem = "全部记录";
                panel.Hide();
                panel.ShowHistory();
                Check(list.TopItem.Index == 0 && list.SelectedIndices[0] == 0 && RowTitle(list, 0) == "另一新条",
                    "reopening at all records selects the newest visible entry");
            }
        }

        private static void CheckOcrAndCapacity(string directory)
        {
            stage = "验证截图识别搜索、预览与复制";
            var store = new HistoryStore(directory);
            Clip image = store.AddImage(SamplePng(120, 40, Color.Maroon));
            const string words = "Invoice ABC-712\r\n差旅发票核对";
            store.SetFavorite(image.Id, true, "报销资料");
            store.SetOcrText(image.Id, image.ImageHash, words);
            string copiedText = null;
            Clip taken = null;
            using (var panel = new HistoryWindow(store, delegate(Clip clip) { taken = clip; }, delegate { }))
            {
                panel.ConfigureOcr(delegate { return "合成识别器"; }, delegate(string value) { copiedText = value; });
                panel.ShowHistory();
                var box = Find<TextBox>(panel, c => c.AccessibleName == "搜索内容或收藏名称");
                var list = Find<ListView>(panel, c => true);
                box.Text = "报销 发票";
                Check(list.VirtualListSize == 1 && ((ResultRow)list.Items[0].Tag).SnippetMatches.Count > 0 &&
                    list.Items[0].Text.Contains("发票"), "alias + OCR words match and recognized text is visible");
                InspectPreview(list, "图片预览", delegate(Form dialog)
                {
                    var tabs = Find<TabControl>(dialog, c => true);
                    var body = Find<RichTextBox>(dialog, c => c.AccessibleName == "已识别文字");
                    Check(tabs.SelectedTab.Text == "图中文字" && body.ReadOnly && body.Text.Contains("Invoice ABC-712"),
                        "OCR match opens selectable text alongside the original image");
                    Find<Button>(dialog, c => c.Text == "复制图中文字").PerformClick();
                    Check(copiedText == words && taken == null, "copy recognized text preserves original line endings");
                    int at = body.Text.IndexOf("发票", StringComparison.Ordinal);
                    body.Select(at, 2);
                    Command(body, Keys.Control | Keys.C, false);
                    Check(copiedText == "发票", "copying selected OCR text uses the same marked-text path");
                }, Keys.Escape);
                Key(list, Keys.Enter);
                Check(taken != null && taken.Id == image.Id && taken.Kind == 3, "Enter on OCR search returns the original image");
            }

            stage = "验证设置里的已用容量和上限";
            store.SetMaxBytes(1);
            bool confirm = false;
            int changed = 0;
            using (var form = new Form())
            using (var feedback = new Label())
            {
                var storage = new StorageOptions(store, delegate { return confirm; }, delegate { ++changed; }, feedback);
                form.Controls.Add(storage);
                form.Show();
                var usage = Find<Label>(storage, c => c.AccessibleName == "当前存储占用");
                var cap = Find<ComboBox>(storage, c => c.AccessibleName == "容量上限");
                var apply = Find<Button>(storage, c => c.Text == "应用上限");
                Check(usage.Text.Contains(StorageOptions.FormatSize(store.ImageBytes)) && usage.Text.Contains("收藏已超出"),
                    "capacity shows image usage and explains protected favorites");
                int tiny = cap.SelectedIndex;
                cap.SelectedIndex = 1;
                apply.PerformClick();
                Check(store.MaxBytes == 100L * 1024 * 1024 && changed == 1 && feedback.Text.Contains("已保存"), "apply chosen budget");
                cap.SelectedIndex = tiny;
                apply.PerformClick();
                Check(changed == 1 && store.MaxBytes > 1, "declining immediate cleanup preserves budget");
                confirm = true;
                apply.PerformClick();
                Check(store.MaxBytes == 1 && changed == 2 && store.Find(image.Id) != null, "confirm lower budget preserves favorite");
            }
        }

        private static void CheckQueuePanel(string directory)
        {
            stage = "验证连续粘贴进度、取消和失败重试";
            var store = new HistoryStore(directory);
            var queue = new PasteQueue();
            var a = store.Add("合成第一段");
            var b = store.Add("合成第二段");
            using (var panel = new HistoryWindow(store, delegate { }, delegate { }))
            {
                panel.ConfigureQueue(queue, delegate { if (!queue.Collecting && !queue.Ready) queue.Start(20); else queue.Finish(); });
                panel.ShowHistory();
                Find<Button>(panel, c => c.Text == "连续粘贴…").PerformClick();
                queue.Record(a, 20);
                queue.Record(null, 21);
                queue.Record(a, 22);
                queue.Record(a, 22);
                queue.Record(a, 23);
                queue.Record(b, 24);
                var progress = Find<Label>(panel, c => c.AccessibleName == "连续粘贴进度");
                Check(queue.Total == 3 && progress.Text.Contains("3 条"), "distinct copy revisions preserve intentional duplicate entries");
                Find<Button>(panel, c => c.Text == "结束并复制第一条").PerformClick();
                Check(queue.Ready && progress.Text.Contains("1 / 3"), "queue freezes in copy order");
                try { queue.Take(delegate { throw new IOException("模拟写入失败"); }); }
                catch (IOException) { }
                Check(queue.Taken == 0 && queue.Failed, "failed native write does not consume a queue item");
                queue.Take(delegate(Guid id) { Check(id == a.Id && !queue.Take(delegate { }), "retry writes once, even if reentered"); });
                Check(queue.Taken == 1 && !queue.Failed, "successful retry advances exactly once");
                try { queue.Take(delegate { throw new IOException("模拟文件移走"); }); }
                catch (IOException) { }
                Find<Button>(panel, c => c.Text == "跳过此条").PerformClick();
                Check(queue.Taken == 2 && progress.Text.Contains("3 / 3"), "skip requires explicit action");
                Find<Button>(panel, c => c.Text == "取消队列").PerformClick();
                Check(!queue.Ready && !queue.Collecting && queue.Total == 0 && !queue.Take(delegate { }),
                    "cancel releases every pending item");
            }
        }

        private static void CheckThumbnails(string directory)
        {
            stage = "测试缩略图的透明度与尺寸";
            Color rose = Color.FromArgb(218, 26, 161), blue = Color.FromArgb(20, 165, 238);
            byte[] landscape = SamplePng(240, 80, rose), portrait = SamplePng(80, 240, blue);
            using (Bitmap scaled = ImageThumbnails.Render(landscape, 36))
            {
                Check(scaled.Size == new Size(36, 12), "thumbnail fits bounds and preserves 3:1 aspect ratio");
                int y = scaled.Height / 2;
                Check(scaled.GetPixel(4, y).A == 0 && Math.Abs(scaled.GetPixel(13, y).A - 96) <= 3 &&
                    scaled.GetPixel(29, y).A == 255, "transparent, translucent and opaque regions survive resizing");
            }

            var store = new HistoryStore(directory);
            store.AddImage(landscape);
            store.AddImage(portrait);
            var images = store.Search("", null, null, false, 3);
            Clip wide = images.Find(c => c.ImageWidth == 240), tall = images.Find(c => c.ImageWidth == 80);
            store.SetFavorite(wide.Id, true, "横向合成样张");
            store.SetFavorite(tall.Id, true, "纵向合成样张");
            Clip taken = null;
            using (var panel = new HistoryWindow(store, delegate(Clip c) { taken = c; }, delegate { }))
            {
                panel.ShowHistory();
                var list = Find<ListView>(panel, c => true);
                var search = Find<TextBox>(panel, c => c.AccessibleName == "搜索内容或收藏名称");
                var kind = Find<ComboBox>(panel, c => c.AccessibleName == "内容类型");
                kind.SelectedItem = "图片";
                search.Text = "横向";
                const BindingFlags flags = BindingFlags.NonPublic | BindingFlags.Instance;
                var cache = (ImageThumbnails)typeof(HistoryWindow).GetField("thumbnails", flags).GetValue(panel);
                int edge = (int)typeof(HistoryWindow).GetMethod("ThumbnailEdge", flags).Invoke(panel, null);
                stage = "测试可见行加载实际图片";
                WaitUntil(delegate
                {
                    Bitmap image;
                    return cache.TryGet(wide, edge, out image) && image != null;
                }, "visible landscape loads from the real background queue");
                Check(list.VirtualListSize == 1 && list.Items[0].Text.Contains("横向合成样张") &&
                    list.Items[0].Text.Contains("收藏") && list.Items[0].Text.Contains("240 × 80"),
                    "thumbnail retains favorite alias, type metadata and original dimensions");
                Check(RowHasColor(list, rose), "visible owner-drawn row includes the landscape pixels");

                stage = "测试快速切换时的缩略图身份";
                search.Text = "纵向";
                search.Text = "横向";
                search.Text = "纵向";
                Check(list.VirtualListSize == 1 && !RowHasColor(list, rose), "virtual row zero never reuses the old picture");
                WaitUntil(delegate
                {
                    Bitmap image;
                    return cache.TryGet(tall, edge, out image) && image != null;
                }, "filtered portrait becomes ready");
                Check(list.Items[0].Text.Contains("纵向合成样张") && RowHasColor(list, blue) && !RowHasColor(list, rose),
                    "rebound row draws the matching portrait");

                stage = "测试缩略图失败后预览与复制原图";
                Color amber = Color.FromArgb(229, 103, 17);
                byte[] recoverable = SamplePng(180, 90, amber);
                store.AddImage(recoverable);
                Clip locked = store.Search("180", null, null, false, 3)[0];
                store.SetFavorite(locked.Id, true, "回退合成样张");
                // Simulate a temporary read error only on this test's payload. Release it before trying full preview.
                string payload = Path.Combine(directory, locked.Id.ToString("N") + ".clipimage");
                using (File.Open(payload, FileMode.Open, FileAccess.Read, FileShare.None))
                {
                    search.Text = "回退";
                    WaitUntil(delegate
                    {
                        Bitmap image;
                        return cache.TryGet(locked, edge, out image) && image == null;
                    }, "failed thumbnail load reaches its fallback state");
                    Check(list.Items[0].Text.Contains("180 × 90") && !RowHasColor(list, amber) && !RowHasColor(list, blue),
                        "failure preserves the row label and does not draw another image");
                }
                InspectPreview(list, "图片预览", delegate(Form dialog)
                {
                    var picture = Find<PictureBox>(dialog, c => c.AccessibleName == "剪贴板图片");
                    Check(picture.Image.Size == new Size(180, 90), "Space reads the original even after thumbnail failure");
                }, Keys.Escape);
                Check(taken == null && list.Focused, "preview leaves selection and clipboard action untouched");
                Key(list, Keys.Enter);
                Check(taken != null && taken.Id == locked.Id && !panel.Visible &&
                    store.ReadImage(taken).SequenceEqual(recoverable),
                    "copy selection still provides the byte-identical original");
            }
        }

        private static byte[] SamplePng(int width, int height, Color ink)
        {
            using (var source = new Bitmap(width, height))
            using (var data = new MemoryStream())
            {
                using (Graphics graphics = Graphics.FromImage(source))
                using (var translucent = new SolidBrush(Color.FromArgb(96, ink)))
                using (var opaque = new SolidBrush(ink))
                {
                    graphics.Clear(Color.Transparent);
                    graphics.FillRectangle(translucent, width / 4, 0, width / 4, height);
                    graphics.FillRectangle(opaque, width / 2, 0, width / 2, height);
                }
                source.Save(data, System.Drawing.Imaging.ImageFormat.Png);
                return data.ToArray();
            }
        }

        private static void WaitUntil(Func<bool> ready, string message)
        {
            var clock = Stopwatch.StartNew();
            while (clock.ElapsedMilliseconds < 6000)
            {
                Application.DoEvents();
                if (ready()) return;
                System.Threading.Thread.Sleep(10);
            }
            throw new InvalidOperationException(message);
        }

        // Exercise the native list's real owner-draw handler, without sampling the screen.
        private static bool RowHasColor(ListView list, Color color)
        {
            ListViewItem item = list.Items[0];
            var bounds = new Rectangle(Point.Empty, list.GetItemRect(0).Size);
            using (var surface = new Bitmap(bounds.Width, bounds.Height))
            {
                using (Graphics graphics = Graphics.FromImage(surface))
                {
                    var args = new DrawListViewSubItemEventArgs(graphics, bounds, item, item.SubItems[0],
                        0, 0, list.Columns[0], ListViewItemStates.Selected);
                    typeof(ListView).GetMethod("OnDrawSubItem", BindingFlags.NonPublic | BindingFlags.Instance)
                        .Invoke(list, new object[] { args });
                }
                for (int y = 1; y < bounds.Height; y += 2)
                    for (int x = 1; x < bounds.Width; x += 2)
                    {
                        Color pixel = surface.GetPixel(x, y);
                        if (Math.Abs(pixel.R - color.R) < 6 && Math.Abs(pixel.G - color.G) < 6 &&
                            Math.Abs(pixel.B - color.B) < 6) return true;
                    }
                return false;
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
        private static bool Command(Control form, Keys chord, bool repeat)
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
