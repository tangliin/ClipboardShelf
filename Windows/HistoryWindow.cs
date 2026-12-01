using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal sealed class HistoryWindow : Form
    {
        private readonly HistoryStore store;
        private readonly Action<Clip> copy;
        private readonly Action settings;
        private Func<bool> syncClipboard;
        private readonly SearchBox search = new SearchBox();
        private readonly ComboBox scope = new ComboBox();
        private readonly ComboBox period = new ComboBox();
        private readonly ComboBox kind = new ComboBox();
        private readonly DateTimePicker start = new DateTimePicker();
        private readonly DateTimePicker end = new DateTimePicker();
        private readonly FlowLayoutPanel range = MakeRow();
        private readonly ResultList list = new ResultList();
        private const int PageSize = 80;
        private int pageLimit = PageSize;
        private bool expanded;
        private bool hasMore;
        private readonly Button more = MakeButton("显示更多");
        private readonly Button collapse = MakeButton("收起");
        private readonly Button backToTop = new Button();
        private readonly ToolTip tips = new ToolTip();
        private readonly Label status = new Label();
        private readonly Button star = MakeButton("收藏");
        private readonly Button rename = MakeButton("命名");
        private readonly Button preview = MakeButton("全文预览");
        private readonly Button remove = MakeButton("删除");
        private readonly Button use = MakeButton("复制所选");
        private readonly ImageList rowHeight = new ImageList();
        private readonly ImageThumbnails thumbnails;
        private readonly Timer thumbnailTimer = new Timer { Interval = 25 };
        private readonly Label searchLabel = MakeLabel("搜索");
        private Font titleFont;
        private int titleLineHeight;
        private int detailLineHeight;
        private static readonly Color Jade = Color.FromArgb(26, 96, 77);
        private static readonly Color Ink = Color.FromArgb(32, 41, 39);
        private static readonly Color Muted = Color.FromArgb(77, 92, 86);
        private ResultSearch resultSearch = new ResultSearch("");
        private readonly Dictionary<int, ResultRow> displayRows = new Dictionary<int, ResultRow>();
        private readonly Label pasteHelp = new Label();
        private const string PasteExplanation = "无法自动粘贴时，可在原输入框按 Ctrl+V。";
        private Func<bool> readAutoPaste;
        private Action<bool> changeAutoPaste;
        private string nextPasteHint;
        private List<Clip> rows = new List<Clip>();
        private bool adjustingRange;
        private bool calendarOpen;

        private readonly Button queueAction = MakeButton("连续粘贴…");
        private readonly Button queueCancel = MakeButton("取消队列");
        private readonly Button queueSkip = MakeButton("跳过此条");
        private readonly Label queueProgress = MakeLabel("");
        private readonly FlowLayoutPanel queueState = MakeRow();
        private PasteQueue pasteQueue;
        private Action<string> copyOcr;
        private Func<string> ocrStatus;

        public HistoryWindow(HistoryStore store, Action<Clip> copy, Action settings)
        {
            this.store = store;
            thumbnails = new ImageThumbnails(store.ReadImage);
            thumbnailTimer.Tick += AdvanceThumbnails;
            VisibleChanged += delegate
            {
                if (!Visible)
                {
                    thumbnailTimer.Stop();
                    thumbnails.Clear();
                }
            };
            this.copy = copy;
            this.settings = settings;
            Text = "拾贴";
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.Font;
            AutoScaleDimensions = new SizeF(6F, 13F);
            titleFont = HeadingFont(Font);
            titleLineHeight = titleFont.Height;
            detailLineHeight = Font.Height;
            ClientSize = new Size(742, 520);
            BackColor = SystemInformation.HighContrast ? SystemColors.Control : Color.FromArgb(245, 248, 246);
            MinimumSize = new Size(560, 350);
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = false;

            var body = new TableLayoutPanel();
            body.Dock = DockStyle.Fill;
            body.Padding = new Padding(14, 11, 14, 9);
            body.ColumnCount = 1;
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            body.RowCount = 8;
            for (int row = 0; row < body.RowCount; ++row)
                body.RowStyles.Add(row == 3 ? new RowStyle(SizeType.Percent, 100) : new RowStyle(SizeType.AutoSize));
            Controls.Add(body);

            var searchBar = new TableLayoutPanel();
            searchBar.AutoSize = true;
            searchBar.Dock = DockStyle.Top;
            searchBar.ColumnCount = 3;
            searchBar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            searchBar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            searchBar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            searchLabel.Font = titleFont;
            searchLabel.ForeColor = SystemInformation.HighContrast ? SystemColors.ControlText : Jade;
            searchLabel.Margin = new Padding(0, 2, 9, 2);
            searchBar.Controls.Add(searchLabel, 0, 0);
            search.AccessibleName = "搜索内容或收藏名称";
            search.Dock = DockStyle.Fill;
            searchBar.Controls.Add(search, 1, 0);
            Button options = MakeButton("设置…");
            options.AccessibleName = "设置";
            options.AccessibleDescription = "全局快捷键、历史保留与粘贴方式";
            searchBar.Controls.Add(options, 2, 0);
            options.Click += delegate { this.settings(); RefreshHistory(); };
            searchBar.TabIndex = 0;
            body.Controls.Add(searchBar, 0, 0);

            var filters = MakeRow();
            filters.TabIndex = 3;
            SetupPicker(scope, "记录范围", "全部记录", "收藏夹");
            SetupPicker(period, "复制日期", "全部日期", "今天", "昨天", "近7天", "上周", "自定义日期");
            SetupPicker(kind, "内容类型", "全部类型", "文本", "链接", "图片", "文件");
            queueAction.Visible = false;
            filters.Controls.AddRange(new Control[] { scope, period, kind, queueAction });
            body.Controls.Add(filters, 0, 1);

            foreach (DateTimePicker day in new DateTimePicker[] { start, end })
            {
                day.Format = DateTimePickerFormat.Short;
                day.Width = 130;
                day.DropDown += delegate { calendarOpen = true; };
                day.CloseUp += delegate { calendarOpen = false; };
            }
            start.AccessibleName = "开始日期";
            end.AccessibleName = "结束日期";
            range.Controls.AddRange(new Control[] { MakeLabel("从"), start, MakeLabel("至"), end });
            range.Visible = false;
            range.TabIndex = 4;
            body.Controls.Add(range, 0, 2);

            list.Dock = DockStyle.Fill;
            list.TabIndex = 1;
            list.View = View.Details;
            list.AccessibleName = "剪贴板历史记录";
            list.HeaderStyle = ColumnHeaderStyle.None;
            list.FullRowSelect = true;
            list.MultiSelect = false;
            list.HideSelection = false;
            list.VirtualMode = true;
            list.BorderStyle = BorderStyle.FixedSingle;
            list.BackColor = SystemColors.Window;
            list.Columns.Add("记录");
            rowHeight.ImageSize = new Size(1, Math.Min(256, titleLineHeight + detailLineHeight + Font.Height));
            list.SmallImageList = rowHeight;
            list.OwnerDraw = true;
            list.DrawSubItem += DrawResult;
            list.HandleCreated += delegate { UpdateRowMetrics(); };
            list.FontChanged += delegate { UpdateRowMetrics(); };
            list.RetrieveVirtualItem += RetrieveRow;
            list.SelectedIndexChanged += delegate { UpdateButtons(); ShowResultCount(); };
            list.SizeChanged += delegate { ResizeColumns(); };
            list.ViewportChanged += UpdateBackToTop;
            list.MouseDoubleClick += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button != MouseButtons.Left) return;
                ListViewItem hit = list.HitTest(e.Location).Item;
                if (hit == null || hit.Index < 0 || hit.Index >= rows.Count) return;
                Clip clicked = rows[hit.Index];
                if (CanTake()) UseClip(clicked);
            };
            body.Controls.Add(list, 0, 3);

            if (!SystemInformation.HighContrast)
            {
                use.FlatStyle = FlatStyle.Flat;
                use.UseVisualStyleBackColor = false;
                use.BackColor = Jade;
                use.ForeColor = Color.White;
                use.FlatAppearance.BorderColor = Jade;
            }
            var actions = MakeRow();
            actions.TabIndex = 2;
            more.Visible = collapse.Visible = false;
            more.AccessibleName = "显示更多";
            more.AccessibleDescription = "显示接下来的 80 条匹配记录";
            collapse.AccessibleName = "收起";
            collapse.AccessibleDescription = "收起展开的记录并回到第一条";
            more.Click += delegate { ShowMore(); };
            collapse.Click += delegate { LoadRows(false); list.Focus(); };
            actions.Controls.AddRange(new Control[] { use, preview, star, rename, remove, more, collapse });
            star.Click += delegate { ToggleFavorite(); };
            rename.Click += delegate { RenameFavorite(); };
            preview.Click += delegate { PreviewSelection(); };
            remove.Click += delegate { DeleteSelection(); };
            use.Click += delegate { UseSelection(); };
            body.Controls.Add(actions, 0, 4);

            pasteHelp.AutoSize = true;
            pasteHelp.Dock = DockStyle.Fill;
            pasteHelp.AccessibleName = "粘贴提示";
            pasteHelp.Visible = false;
            body.Controls.Add(pasteHelp, 0, 6);
            queueState.Visible = false;
            queueProgress.AccessibleName = "连续粘贴进度";
            queueState.Controls.AddRange(new Control[] { queueProgress, queueSkip, queueCancel });
            body.Controls.Add(queueState, 0, 5);

            status.Dock = DockStyle.Fill;
            status.AutoSize = true;
            status.AccessibleName = "操作状态";
            status.Margin = new Padding(3, 4, 3, 2);
            var footer = new TableLayoutPanel { Dock = DockStyle.Fill, AutoSize = true,
                Margin = Padding.Empty, ColumnCount = 2, RowCount = 1, TabIndex = 6 };
            backToTop.Text = "↑";
            backToTop.AccessibleName = "回到顶部";
            backToTop.AccessibleDescription = "回到结果顶部并选中第一条";
            backToTop.FlatStyle = FlatStyle.System;
            backToTop.Size = new Size(30, Math.Max(Font.Height + 8, 24));
            backToTop.Margin = Padding.Empty;
            backToTop.Anchor = AnchorStyles.Right;
            backToTop.Visible = false;
            backToTop.Click += delegate { SelectAndReveal(0); };
            tips.SetToolTip(backToTop, "回到顶部");
            footer.MinimumSize = new Size(0, backToTop.Height);
            footer.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            footer.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, backToTop.Width + 4));
            footer.Controls.Add(status, 0, 0);
            footer.Controls.Add(backToTop, 1, 0);
            body.Controls.Add(footer, 0, 7);

            search.TextChanged += delegate { if (Visible) LoadRows(false); };
            scope.SelectedIndexChanged += delegate { LoadRows(false); };
            kind.SelectedIndexChanged += delegate { LoadRows(false); };
            period.SelectedIndexChanged += delegate { range.Visible = period.SelectedIndex == 5; LoadRows(false); };
            start.ValueChanged += DatesChanged;
            end.ValueChanged += DatesChanged;
            UpdateButtons();
        }

        private static FlowLayoutPanel MakeRow()
        {
            return new FlowLayoutPanel { AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                Dock = DockStyle.Top, Margin = Padding.Empty, WrapContents = true };
        }

        private static Button MakeButton(string title)
        {
            return new Button { Text = title, AutoSize = true, AutoSizeMode = AutoSizeMode.GrowAndShrink,
                FlatStyle = FlatStyle.System, Padding = new Padding(4, 1, 4, 1) };
        }

        private static Label MakeLabel(string text)
        {
            return new Label { Text = text, AutoSize = true, Anchor = AnchorStyles.Left };
        }

        private static void SetupPicker(ComboBox box, string name, params string[] entries)
        {
            box.AccessibleName = name;
            box.DropDownStyle = ComboBoxStyle.DropDownList;
            box.Items.AddRange(entries);
            box.SelectedIndex = 0;
            box.Width = 106;
        }

        internal void ConfigureQueue(PasteQueue queue, Action primary)
        {
            pasteQueue = queue;
            queueAction.Visible = true;
            queueAction.Click += delegate { primary(); };
            queueCancel.Click += delegate { queue.Cancel(); };
            queueSkip.Click += delegate { queue.Skip(); };
            queue.Changed += RefreshQueue;
            RefreshQueue();
        }

        internal void RefreshQueue()
        {
            if (pasteQueue == null) return;
            queueAction.Text = pasteQueue.Collecting ? (pasteQueue.Total == 0 ? "结束收集" : "结束并复制第一条") :
                pasteQueue.Ready ? "复制下一条" : "连续粘贴…";
            queueProgress.Text = pasteQueue.Progress + (pasteQueue.Ready ? "　" + pasteQueue.Hint : "");
            queueState.Visible = pasteQueue.Collecting || pasteQueue.Ready;
            queueSkip.Visible = pasteQueue.Failed;
        }

        internal void ConfigureOcr(Func<string> statusProvider, Action<string> copyText)
        {
            ocrStatus = statusProvider;
            copyOcr = copyText;
        }

        public void ConfigureAutoPaste(Func<bool> enabled, Action<bool> change)
        {
            readAutoPaste = enabled;
            changeAutoPaste = change;
            SyncAutoPaste();
        }

        public void ShowPasteHint(string message)
        {
            if (IsDisposed) return;
            if (Visible) SetPasteHint(message);
            else nextPasteHint = message;
        }

        private void SetPasteHint(string message)
        {
            pasteHelp.Text = message ?? "";
            pasteHelp.Visible = !String.IsNullOrEmpty(message);
        }

        private bool AutoPasteEnabled { get { return readAutoPaste != null && readAutoPaste(); } }

        private void SyncAutoPaste()
        {
            use.Text = AutoPasteSelection ? "粘贴所选" : "复制所选";
        }

        private bool AutoPasteSelection
        {
            get { Clip clip = Selected; return AutoPasteEnabled && (clip == null || clip.Kind < 3); }
        }

        internal CheckBox CreatePasteOption(Label feedback)
        {
            var option = new CheckBox { Text = "取用后粘贴到原输入框", AutoSize = true, Checked = AutoPasteEnabled,
                AccessibleDescription = PasteExplanation };
            bool restoring = false;
            option.CheckedChanged += delegate
            {
                if (restoring) return;
                try { changeAutoPaste(option.Checked); feedback.Text = "粘贴方式已保存。"; }
                catch (Exception ex) { feedback.Text = "无法保存自动粘贴设置：" + ex.Message; }
                restoring = true;
                try { option.Checked = AutoPasteEnabled; }
                finally { restoring = false; }
                SyncAutoPaste();
                if (rows.Count > 0) ShowResultCount();
            };
            return option;
        }

        public void ShowHistory()
        {
            if (IsDisposed) return;
            if (!Enabled)
            {
                if (Form.ActiveForm != null) Form.ActiveForm.Activate();
                return;
            }
            if (!Visible)
            {
                search.Clear();
                SetPasteHint(nextPasteHint);
                nextPasteHint = null;
            }
            SyncAutoPaste();
            if (WindowState == FormWindowState.Minimized) WindowState = FormWindowState.Normal;
            Show();
            LoadRows(false);
            Activate();
            search.Focus();
            search.SelectAll();
        }

        public void RefreshHistory()
        {
            if (Visible && !IsDisposed) LoadRows(true);
        }

        internal void RefreshAfterCopy()
        {
            if (Visible && !IsDisposed) LoadRows(true, true);
        }

        private void DatesChanged(object sender, EventArgs e)
        {
            if (adjustingRange) return;
            adjustingRange = true;
            try
            {
                if (start.Value.Date > end.Value.Date)
                {
                    if (sender == start) end.Value = start.Value.Date;
                    else start.Value = end.Value.Date;
                }
            }
            finally { adjustingRange = false; }
            if (period.SelectedIndex == 5) LoadRows(false);
        }

        private void GetDateRange(out DateTime? from, out DateTime? until)
        {
            DateTime today = DateTime.Today;
            from = null;
            until = null;
            switch (period.SelectedIndex)
            {
                case 1: from = today; until = today.AddDays(1); break;
                case 2: from = today.AddDays(-1); until = today; break;
                case 3: from = today.AddDays(-6); until = today.AddDays(1); break;
                case 4:
                    int daysSinceMonday = ((int)today.DayOfWeek + 6) % 7;
                    DateTime monday = today.AddDays(-daysSinceMonday);
                    from = monday.AddDays(-7); until = monday; break;
                case 5: from = start.Value.Date; until = end.Value.Date.AddDays(1); break;
            }
        }

        private Clip Selected
        {
            get
            {
                int index = list.SelectedIndices.Count == 0 ? -1 : list.SelectedIndices[0];
                return index >= 0 && index < rows.Count ? rows[index] : null;
            }
        }

        private void SelectAndReveal(int index)
        {
            if (index < 0 || index >= rows.Count) return;
            list.SelectedIndices.Clear();
            list.SelectedIndices.Add(index);
            list.Items[index].Focused = true;
            list.EnsureVisible(index);
            list.Focus();
            UpdateBackToTop();
        }

        private void ShowMore()
        {
            if (!hasMore) return;
            int firstNew = rows.Count;
            pageLimit += PageSize;
            expanded = true;
            LoadRows(true);
            SelectAndReveal(firstNew);
        }

        private void UpdateBackToTop()
        {
            if (Disposing || IsDisposed || list.IsDisposed) return;
            var first = list.IsHandleCreated && list.VirtualListSize > 0 ? list.TopItem : null;
            backToTop.Visible = first != null && first.Index > 0;
        }

        private void LoadRows(bool preserve, bool newCopy = false)
        {
            if (!preserve)
            {
                pageLimit = PageSize;
                expanded = false;
            }
            Clip selected = preserve ? Selected : null;
            int oldRow = selected == null ? 0 : list.SelectedIndices[0];
            var top = preserve && rows.Count > 0 && list.IsHandleCreated ? list.TopItem : null;
            int oldTop = top == null ? 0 : top.Index;
            Clip anchor = oldTop > 0 && oldTop < rows.Count ? rows[oldTop] : null;
            bool followHead = !preserve || (newCopy && oldRow == 0 && oldTop == 0);
            DateTime? from, until;
            GetDateRange(out from, out until);
            try
            {
                // Read one extra match to distinguish a full last page from a page with more results.
                // Keep the reader's last selected row if a new copy pushes it just beyond the boundary.
                bool atBoundary = newCopy && selected != null && oldRow == pageLimit - 1;
                List<Clip> next = store.Search(search.Text, from, until, scope.SelectedIndex == 1,
                    kind.SelectedIndex, pageLimit + (atBoundary ? 2 : 1));
                if (atBoundary && next.Count > pageLimit && next[pageLimit].Id == selected.Id) pageLimit++;
                hasMore = next.Count > pageLimit;
                if (hasMore) next.RemoveRange(pageLimit, next.Count - pageLimit);
                list.BeginUpdate();
                try
                {
                    list.SelectedIndices.Clear();
                    rows = next;
                    resultSearch = new ResultSearch(search.Text);
                    displayRows.Clear();
                    list.VirtualListSize = rows.Count;
                    if (rows.Count > 0)
                    {
                        int index = selected == null || followHead ? 0 : rows.FindIndex(delegate(Clip c) { return c.Id == selected.Id; });
                        if (index < 0) index = Math.Min(oldRow, rows.Count - 1);
                        list.SelectedIndices.Add(index);
                        list.Items[index].Focused = true;
                        if (followHead) list.EnsureVisible(0);
                        else if (anchor != null)
                        {
                            int first = rows.FindIndex(delegate(Clip c) { return c.Id == anchor.Id; });
                            // Recopying the old viewport anchor itself moves it to the head. Keep reading at
                            // the previous depth in that case instead of jumping to its new position.
                            if (newCopy && first == 0) first = Math.Min(oldTop, rows.Count - 1);
                            if (first >= 0 && list.TopItem != null && list.TopItem.Index != first)
                                list.TopItem = list.Items[first];
                        }
                    }
                    list.Invalidate();
                }
                finally { list.EndUpdate(); }
                ResizeColumns();
                ScheduleThumbnails();
                more.Visible = hasMore;
                collapse.Visible = expanded;
                UpdateBackToTop();
                UpdateButtons();
                ShowResultCount();
            }
            catch (Exception ex)
            {
                list.SelectedIndices.Clear();
                rows.Clear();
                list.VirtualListSize = 0;
                hasMore = more.Visible = false;
                collapse.Visible = expanded;
                UpdateBackToTop();
                UpdateButtons();
                SetStatus("读取历史失败：" + ex.Message, true);
            }
        }

        private void RetrieveRow(object sender, RetrieveVirtualItemEventArgs e)
        {
            if (e.ItemIndex < 0 || e.ItemIndex >= rows.Count)
            {
                e.Item = new ListViewItem(new string[] { "", "", "" });
                return;
            }
            Clip clip = rows[e.ItemIndex];
            ResultRow result;
            if (!displayRows.TryGetValue(e.ItemIndex, out result))
            {
                result = DescribeRow(clip);
                if (displayRows.Count >= 256) displayRows.Clear();
                displayRows[e.ItemIndex] = result;
            }
            // Keep the native item's accessible text meaningful even when custom drawing is active.
            string description = (e.ItemIndex + 1) + ". " + (clip.Favorite ? "收藏　" : "") + result.Title
                + (String.IsNullOrEmpty(result.Snippet) ? "" : "　" + result.Snippet) + "　"
                + KindLabel(clip) + "　" + clip.CopiedUtc.ToLocalTime().ToString("g");
            e.Item = new ListViewItem(description) { Tag = result };
        }

        private ResultRow DescribeRow(Clip clip)
        {
            if (clip.Kind == 3)
            {
                if (!String.IsNullOrWhiteSpace(search.Text) && !String.IsNullOrWhiteSpace(clip.OcrText))
                {
                    var found = resultSearch.Row(clip.OcrText, String.IsNullOrWhiteSpace(clip.Name) ? clip.Text : clip.Name);
                    if (found.SnippetMatches.Count != 0) return found;
                }
                string size = clip.ImageByteCount < 1024 ? clip.ImageByteCount + " B" :
                    clip.ImageByteCount < 1024 * 1024 ? (clip.ImageByteCount / 1024d).ToString("0.#") + " KB" :
                    (clip.ImageByteCount / (1024d * 1024)).ToString("0.#") + " MB";
                return resultSearch.Row(clip.Text + "\r\nPNG · " + size, clip.Name);
            }
            if (clip.Kind != 4) return resultSearch.Row(clip.Text, clip.Name);

            string[] paths = clip.FilePaths;
            bool named = !String.IsNullOrWhiteSpace(clip.Name);
            string title = named ? clip.Name : FileName(paths[0]);
            if (paths.Length == 1 || !String.IsNullOrWhiteSpace(search.Text))
                return resultSearch.Row(clip.Text, title);

            // Keep the common unfiltered row small, even for a long shell selection.
            int startAt = named ? 0 : 1;
            int count = Math.Min(3, paths.Length - startAt);
            var names = new string[count];
            for (int i = 0; i < count; i++) names[i] = FileName(paths[startAt + i]);
            string summary = String.Join(" · ", names) + (startAt + count < paths.Length ? " …" : "");
            return resultSearch.Row(summary, title);
        }

        private static string FileName(string path)
        {
            string trimmed = path.TrimEnd('\\', '/');
            int slash = Math.Max(trimmed.LastIndexOf('\\'), trimmed.LastIndexOf('/'));
            return slash >= 0 ? trimmed.Substring(slash + 1) : path;
        }

        private static string KindLabel(Clip clip)
        {
            switch (clip.Kind)
            {
                case 2: return "链接";
                case 3: return String.IsNullOrWhiteSpace(clip.Name) ? "图片" : clip.Text;
                case 4: return "文件 · " + clip.FileCount + " 项";
                default: return "文本";
            }
        }

        private void ResizeColumns()
        {
            int width = Math.Max(1, list.ClientSize.Width - 1);
            if (list.Columns.Count != 0 && list.Columns[0].Width != width) list.Columns[0].Width = width;
        }

        private static Font HeadingFont(Font basis)
        {
            return new Font(basis.FontFamily, basis.SizeInPoints + 0.8f, basis.Style | FontStyle.Bold,
                GraphicsUnit.Point, basis.GdiCharSet);
        }

        private void UpdateRowMetrics()
        {
            if (!list.IsHandleCreated || list.Disposing || Disposing) return;
            var old = titleFont;
            titleFont = HeadingFont(list.Font);
            searchLabel.Font = titleFont;
            old.Dispose();
            using (Graphics g = list.CreateGraphics())
            {
                const TextFormatFlags measure = TextFormatFlags.NoPadding | TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix;
                titleLineHeight = TextRenderer.MeasureText(g, "国Ag", titleFont, Size.Empty, measure).Height;
                detailLineHeight = TextRenderer.MeasureText(g, "国Ag", list.Font, Size.Empty, measure).Height;
                int height = Math.Min(256, titleLineHeight + detailLineHeight + (int)Math.Ceiling(10 * g.DpiY / 96));
                if (rowHeight.ImageSize.Height != height) rowHeight.ImageSize = new Size(1, height);
            }
            list.Invalidate();
        }

        private static string RowTime(DateTime local)
        {
            if (local.Date == DateTime.Today) return "今天 " + local.ToString("HH:mm");
            if (local.Date == DateTime.Today.AddDays(-1)) return "昨天 " + local.ToString("HH:mm");
            return local.ToString(local.Year == DateTime.Today.Year ? "MM-dd HH:mm" : "yyyy-MM-dd HH:mm");
        }

        private const TextFormatFlags LineFlags = TextFormatFlags.NoPrefix | TextFormatFlags.NoPadding |
            TextFormatFlags.SingleLine | TextFormatFlags.VerticalCenter | TextFormatFlags.EndEllipsis |
            TextFormatFlags.PreserveGraphicsClipping;

        private void DrawResult(object sender, DrawListViewSubItemEventArgs e)
        {
            if (e.ItemIndex < 0 || e.ItemIndex >= rows.Count) return;
            ResultRow result = e.Item.Tag as ResultRow;
            if (result == null) return;
            Clip clip = rows[e.ItemIndex];
            bool selected = list.SelectedIndices.Contains(e.ItemIndex);
            bool contrast = SystemInformation.HighContrast;
            Color background = selected ? (contrast ? SystemColors.Highlight : Color.FromArgb(223, 239, 231)) : SystemColors.Window;
            Color foreground = contrast ? (selected ? SystemColors.HighlightText : SystemColors.WindowText) : Ink;
            Color secondary = contrast ? foreground : Muted;
            Rectangle r = e.Bounds;
            using (var brush = new SolidBrush(background)) e.Graphics.FillRectangle(brush, r);
            if (selected && !contrast)
                using (var brush = new SolidBrush(Jade)) e.Graphics.FillRectangle(brush, r.X, r.Y, 3, r.Height);

            int gap = Math.Max(6, Font.Height / 2);
            int rankWidth = Math.Max(2 * Font.Height, TextRenderer.MeasureText((e.ItemIndex + 1).ToString(), list.Font).Width);
            var number = new Rectangle(r.X + gap, r.Y, rankWidth, r.Height);
            TextRenderer.DrawText(e.Graphics, (e.ItemIndex + 1).ToString(), list.Font, number,
                contrast ? foreground : (e.ItemIndex < 9 ? Jade : Muted), LineFlags | TextFormatFlags.HorizontalCenter);
            string when = RowTime(clip.CopiedUtc.ToLocalTime());
            string type = (clip.Favorite ? "★ 收藏 · " : "") + KindLabel(clip);
            int timeWidth = Math.Max(TextRenderer.MeasureText(e.Graphics, when, list.Font, Size.Empty, TextFormatFlags.NoPadding).Width,
                TextRenderer.MeasureText(e.Graphics, type, list.Font, Size.Empty, TextFormatFlags.NoPadding).Width) + gap;
            int right = r.Right - gap;
            int itemX = number.Right + gap;
            if (clip.Kind == 3)
            {
                int edge = ThumbnailEdge();
                var tile = new Rectangle(itemX, r.Y + (r.Height - edge) / 2, edge, edge);
                Bitmap image;
                if (!thumbnails.TryGet(clip, edge, out image)) ScheduleThumbnails();
                if (image != null) DrawThumbnail(e.Graphics, tile, image, foreground, contrast);
                else
                {
                    int glyph = Math.Min(edge, Math.Max(12, list.Font.Height));
                    DrawMediaGlyph(e.Graphics, new Rectangle(tile.X + (edge - glyph) / 2,
                        tile.Y + (edge - glyph) / 2, glyph, glyph), true, contrast ? foreground : Jade);
                }
                itemX += edge + gap;
            }
            else if (clip.Kind == 4)
            {
                int glyph = Math.Max(12, list.Font.Height);
                DrawMediaGlyph(e.Graphics, new Rectangle(itemX, r.Y + (r.Height - glyph) / 2, glyph, glyph),
                    false, contrast ? foreground : Jade);
                itemX += glyph + gap;
            }
            int itemWidth = Math.Max(1, right - timeWidth - gap - itemX);
            int titleY = r.Y + (r.Height - titleLineHeight - detailLineHeight) / 2;
            int detailY = titleY + titleLineHeight + 1;
            int textY = String.IsNullOrEmpty(result.Snippet) ? r.Y + (r.Height - titleLineHeight) / 2 : titleY;
            DrawLine(e.Graphics, new Rectangle(itemX, textY, itemWidth, titleLineHeight + 1),
                result.Title, result.TitleMatches, titleFont, foreground, contrast, selected);
            DrawLine(e.Graphics, new Rectangle(itemX, detailY, itemWidth, detailLineHeight + 1),
                result.Snippet, result.SnippetMatches, list.Font, secondary, contrast, selected);
            var meta = new Rectangle(right - timeWidth, titleY, timeWidth, titleLineHeight);
            TextRenderer.DrawText(e.Graphics, when, list.Font, meta, secondary, LineFlags | TextFormatFlags.Right);
            meta.Y = detailY;
            meta.Height = detailLineHeight;
            TextRenderer.DrawText(e.Graphics, type, list.Font, meta, secondary, LineFlags | TextFormatFlags.Right);
            if (selected && list.Focused) ControlPaint.DrawFocusRectangle(e.Graphics, Rectangle.Inflate(r, -1, -1), foreground, background);
        }

        private int ThumbnailEdge()
        {
            int margin = Math.Max(4, detailLineHeight / 3);
            return Math.Max(1, Math.Min(ImageThumbnails.MaxEdge, rowHeight.ImageSize.Height - margin));
        }

        private void ScheduleThumbnails()
        {
            if (!IsDisposed && !Disposing && Visible && WindowState != FormWindowState.Minimized && !thumbnailTimer.Enabled)
                thumbnailTimer.Start();
        }

        private void AdvanceThumbnails(object sender, EventArgs e)
        {
            if (!Visible || IsDisposed || Disposing || !list.IsHandleCreated || WindowState == FormWindowState.Minimized)
            {
                thumbnailTimer.Stop();
                thumbnails.Clear();
                return;
            }
            var visible = new List<Clip>();
            int first = -1, last = -1;
            if (rows.Count != 0)
            {
                ListViewItem top = list.TopItem;
                if (top != null) first = top.Index;
            }
            Rectangle viewport = list.ClientRectangle;
            for (int i = first; i >= 0 && i < rows.Count && visible.Count < ImageThumbnails.Capacity; ++i)
            {
                Rectangle bounds = list.GetItemRect(i);
                if (bounds.IsEmpty || bounds.Top >= viewport.Bottom) break;
                last = i;
                if (bounds.IntersectsWith(viewport) && rows[i].Kind == 3) visible.Add(rows[i]);
            }
            Guid? changed;
            if (!thumbnails.Advance(visible, ThumbnailEdge(), out changed)) thumbnailTimer.Stop();
            if (!changed.HasValue) return;
            for (int i = first; i >= 0 && i <= last; ++i)
                if (rows[i].Id == changed.Value)
                {
                    list.Invalidate(list.GetItemRect(i));
                    break;
                }
        }

        private static void DrawThumbnail(Graphics g, Rectangle tile, Bitmap image, Color foreground, bool contrast)
        {
            var photo = new Rectangle(tile.X + (tile.Width - image.Width) / 2,
                tile.Y + (tile.Height - image.Height) / 2, image.Width, image.Height);
            using (var paper = new SolidBrush(contrast ? SystemColors.Window : Color.FromArgb(251, 252, 251)))
                g.FillRectangle(paper, photo);
            if (!contrast)
            {
                int cell = Math.Max(3, (int)Math.Round(4 * g.DpiX / 96));
                using (var gray = new SolidBrush(Color.FromArgb(216, 222, 219)))
                    for (int y = 0; y < photo.Height; y += cell)
                        for (int x = (y / cell % 2) * cell; x < photo.Width; x += 2 * cell)
                            g.FillRectangle(gray, photo.X + x, photo.Y + y, Math.Min(cell, photo.Width - x),
                                Math.Min(cell, photo.Height - y));
            }
            g.DrawImageUnscaled(image, photo.Location);
            Color border = contrast ? foreground : Color.FromArgb(157, 172, 165);
            using (var pen = new Pen(border))
                g.DrawRectangle(pen, photo.X - 1, photo.Y - 1, photo.Width + 1, photo.Height + 1);
        }

        private static void DrawMediaGlyph(Graphics graphics, Rectangle area, bool image, Color color)
        {
            int x = area.X, y = area.Y, s = area.Width - 2;
            using (var pen = new Pen(color, Math.Max(1f, graphics.DpiX / 96f)))
            {
                if (image)
                {
                    graphics.DrawRectangle(pen, x, y + s / 8, s, s * 3 / 4);
                    graphics.DrawLines(pen, new Point[] { new Point(x + s / 8, y + s * 3 / 4),
                        new Point(x + s / 2, y + s / 3), new Point(x + s * 7 / 8, y + s * 3 / 4) });
                }
                else
                {
                    graphics.DrawPolygon(pen, new Point[] { new Point(x + s / 8, y), new Point(x + s * 5 / 8, y),
                        new Point(x + s * 7 / 8, y + s / 4), new Point(x + s * 7 / 8, y + s), new Point(x + s / 8, y + s) });
                    graphics.DrawLine(pen, x + s / 3, y + s * 5 / 8, x + s * 2 / 3, y + s * 5 / 8);
                }
            }
        }

        private static void DrawLine(Graphics graphics, Rectangle rect, string text, List<MatchSpan> matches,
                                     Font font, Color foreground, bool contrast, bool selected)
        {
            if (String.IsNullOrEmpty(text)) return;
            int pos = 0;
            foreach (MatchSpan span in matches)
            {
                if (span.Start > pos) DrawPart(graphics, ref rect, text.Substring(pos, span.Start - pos), font, foreground, Color.Empty);
                if (rect.Width <= 0) return;
                Color hitBg = contrast ? (selected ? SystemColors.Window : SystemColors.Highlight) : Color.FromArgb(246, 225, 155);
                Color hitFg = contrast ? (selected ? SystemColors.WindowText : SystemColors.HighlightText) : Ink;
                DrawPart(graphics, ref rect, text.Substring(span.Start, span.Length), font, hitFg, hitBg);
                pos = span.Start + span.Length;
            }
            if (pos < text.Length) DrawPart(graphics, ref rect, text.Substring(pos), font, foreground, Color.Empty);
        }

        private static void DrawPart(Graphics graphics, ref Rectangle left, string text, Font font, Color ink, Color fill)
        {
            if (left.Width <= 0) return;
            Size size = TextRenderer.MeasureText(graphics, text, font, Size.Empty, TextFormatFlags.NoPadding | TextFormatFlags.NoPrefix | TextFormatFlags.SingleLine);
            int width = Math.Min(left.Width, size.Width);
            var run = new Rectangle(left.X, left.Y, width, left.Height);
            if (!fill.IsEmpty) using (var brush = new SolidBrush(fill)) graphics.FillRectangle(brush, run);
            TextRenderer.DrawText(graphics, text, font, run, ink, LineFlags);
            left.X += width;
            left.Width -= width;
        }

        private sealed class ResultList : ListView
        {
            internal ResultList() { DoubleBuffered = true; }
            internal event Action ViewportChanged;

            protected override void WndProc(ref Message m)
            {
                base.WndProc(ref m);
                // Native scrollbar, wheel, keyboard and programmatic scrolling can each change TopItem.
                const int WM_SIZE = 0x0005, WM_KEYDOWN = 0x0100, WM_VSCROLL = 0x0115, WM_MOUSEWHEEL = 0x020A;
                const int LVM_ENSUREVISIBLE = 0x1013, LVM_SCROLL = 0x1014;
                if (ViewportChanged != null && (m.Msg == WM_VSCROLL || m.Msg == WM_MOUSEWHEEL ||
                    m.Msg == WM_KEYDOWN || m.Msg == WM_SIZE || m.Msg == LVM_SCROLL || m.Msg == LVM_ENSUREVISIBLE))
                    ViewportChanged();
            }
        }

        private void UpdateButtons()
        {
            Clip clip = Selected;
            bool hasClip = clip != null;
            star.Enabled = preview.Enabled = remove.Enabled = use.Enabled = hasClip;
            rename.Enabled = hasClip && clip.Favorite;
            star.Text = rename.Enabled ? "取消收藏" : "收藏";
            preview.Text = hasClip && clip.Kind == 3 ? "图片预览" : hasClip && clip.Kind == 4 ? "文件列表" : "全文预览";
            SyncAutoPaste();
        }

        private void ShowResultCount()
        {
            string action = AutoPasteSelection ? "回车粘贴" : "回车复制";
            if (AutoPasteEnabled && !AutoPasteSelection) action += "，到支持该格式的位置按 Ctrl+V";
            SetStatus(rows.Count == 0 ? "没有匹配的记录。" :
                (hasMore ? "已显示 " : "") + rows.Count + " 条记录　·　" + action + "　·　Ctrl+1–9 取用　·　Tab 进入列表，空格预览", false);
        }

        private void SetStatus(string text, bool error)
        {
            status.ForeColor = error && !SystemInformation.HighContrast ? Color.Firebrick : SystemColors.ControlText;
            status.Text = text;
        }

        internal void SetClipboardSync(Func<bool> sync) { syncClipboard = sync; }

        private bool CanTake()
        {
            if (syncClipboard == null || syncClipboard()) return true;
            SetStatus("正在读取最新复制，请稍后再取用。", false);
            return false;
        }

        private void UseSelection()
        {
            if (!CanTake()) return;
            Clip clip = Selected;
            if (clip != null) UseClip(clip);
        }

        private void UseClip(Clip clip)
        {
            Hide();
            try { copy(clip); }
            catch (Exception ex)
            {
                Show();
                Activate();
                SetStatus("取用失败：" + ex.Message, true);
            }
        }

        private void ToggleFavorite()
        {
            Clip clip = Selected;
            if (clip != null) SaveFavorite(clip, !clip.Favorite, "");
        }

        private void SaveFavorite(Clip clip, bool favorite, string name)
        {
            try
            {
                store.SetFavorite(clip.Id, favorite, name);
                RefreshHistory();
            }
            catch (Exception ex) { SetStatus("更新收藏失败：" + ex.Message, true); }
        }

        private void RenameFavorite()
        {
            Clip clip = Selected;
            if (clip == null || !clip.Favorite) return;
            using (var dialog = MakeDialog("收藏名称", new Size(350, 115)))
            {
                dialog.FormBorderStyle = FormBorderStyle.FixedDialog;
                var field = new TextBox { Text = clip.Name ?? "", Dock = DockStyle.Top, AccessibleName = "收藏名称" };
                var save = MakeButton("保存");
                save.DialogResult = DialogResult.OK;
                var cancel = MakeButton("取消");
                cancel.DialogResult = DialogResult.Cancel;
                var buttons = MakeRow();
                buttons.Dock = DockStyle.Bottom;
                buttons.FlowDirection = FlowDirection.RightToLeft;
                buttons.Controls.AddRange(new Control[] { cancel, save });
                dialog.Controls.Add(buttons);
                dialog.Controls.Add(field);
                dialog.Controls.Add(new Label { Text = "收藏名称（可留空）", AutoSize = true, Dock = DockStyle.Top });
                dialog.AcceptButton = save;
                dialog.CancelButton = cancel;
                dialog.Shown += delegate { field.Focus(); field.SelectAll(); };
                if (dialog.ShowDialog(this) == DialogResult.OK) SaveFavorite(clip, true, field.Text.Trim());
            }
        }

        private static Form MakeDialog(string title, Size size)
        {
            return new Form { Text = title, Font = SystemFonts.MessageBoxFont, AutoScaleMode = AutoScaleMode.Font,
                AutoScaleDimensions = new SizeF(6F, 13F), ClientSize = size, Padding = new Padding(10),
                ShowInTaskbar = false, StartPosition = FormStartPosition.CenterParent,
                MaximizeBox = false, MinimizeBox = false };
        }

        private void PreviewSelection()
        {
            Clip clip = Selected;
            if (clip == null) return;
            try { ShowPreview(clip); }
            catch (Exception ex) { SetStatus("无法预览：" + ex.Message, true); }
            list.Focus();
        }

        private void ShowPreview(Clip clip)
        {
            string caption = clip.Kind == 3 ? "图片预览" : clip.Kind == 4 ? "文件列表" : "全文预览";
            using (var stream = clip.Kind == 3 ? new MemoryStream(store.ReadImage(clip), false) : null)
            using (var image = stream != null ? Image.FromStream(stream) : null)
            using (var dialog = MakeDialog(caption, new Size(620, 375)))
            {
                dialog.MinimumSize = new Size(310, 200);
                Control content;
                if (image != null)
                {
                    content = ImagePreview(dialog, clip, image);
                }
                else if (clip.Kind == 4) content = MakeFileList(clip.FilePaths);
                else
                {
                    var text = new RichTextBox { ReadOnly = true, DetectUrls = false, BackColor = SystemColors.Window,
                        Font = Font, HideSelection = false, AccessibleName = "记录全文", Text = clip.Text };
                    dialog.Shown += delegate { text.Focus(); HighlightTerms(text, search.Text); };
                    content = text;
                }
                content.Dock = DockStyle.Fill;
                var close = MakeButton("关闭");
                close.DialogResult = DialogResult.Cancel;
                var buttons = MakeRow();
                buttons.Dock = DockStyle.Bottom;
                buttons.FlowDirection = FlowDirection.RightToLeft;
                buttons.Controls.Add(close);
                if (clip.Kind >= 3)
                {
                    buttons.Controls.Add(MakeLabel(clip.Kind == 3 ? clip.ImageWidth + " × " + clip.ImageHeight + " 像素" : KindLabel(clip)));
                    if (clip.Kind == 4) dialog.Shown += delegate { if (content.CanFocus) content.Focus(); };
                }
                dialog.Controls.Add(content);
                dialog.Controls.Add(buttons);
                dialog.CancelButton = close;
                dialog.KeyPreview = true;
                dialog.KeyDown += delegate(object sender, KeyEventArgs e)
                {
                    if (e.KeyData == Keys.Space || e.KeyData == Keys.Escape)
                    {
                        e.SuppressKeyPress = true;
                        dialog.DialogResult = DialogResult.Cancel;
                    }
                };
                dialog.ShowDialog(this);
            }
        }

        private Control ImagePreview(Form dialog, Clip clip, Image image)
        {
            var tabs = new TabControl { AccessibleName = "图片预览内容" };
            var photo = new TabPage("原图");
            photo.Controls.Add(new PictureBox { Image = image, Dock = DockStyle.Fill, SizeMode = PictureBoxSizeMode.Zoom,
                BackColor = SystemColors.Window, AccessibleName = "剪贴板图片" });
            var words = new TabPage("图中文字") { Padding = new Padding(6) };
            var box = new OcrBox { Dock = DockStyle.Fill, ReadOnly = true, DetectUrls = false, HideSelection = false,
                BackColor = SystemColors.Window, AccessibleName = "已识别文字" };
            var tools = MakeRow();
            tools.Dock = DockStyle.Bottom;
            var copyAll = MakeButton("复制图中文字");
            var message = MakeLabel("");
            words.SizeChanged += delegate { message.MaximumSize = new Size(Math.Max(140, words.ClientSize.Width - 24), 0); };
            tools.Controls.AddRange(new Control[] { copyAll, message });
            words.Controls.Add(box);
            words.Controls.Add(tools);
            tabs.TabPages.Add(photo);
            tabs.TabPages.Add(words);
            Action<string> write = delegate(string text)
            {
                if (String.IsNullOrEmpty(text) || copyOcr == null) return;
                try { copyOcr(text); message.Text = "已复制"; }
                catch (Exception ex) { message.Text = "复制失败：" + ex.Message; }
            };
            string originalText = null;
            box.CopySelection = delegate { write(box.SelectedText); };
            copyAll.Click += delegate { write(originalText); };
            var timer = new Timer { Interval = 1000 };
            Action sync = delegate
            {
                Clip current = store.Find(clip.Id);
                string text = current == null ? clip.OcrText : current.OcrText;
                originalText = text;
                box.Text = text ?? "";
                copyAll.Enabled = copyOcr != null && box.Text.Length > 0;
                if (text != null)
                {
                    timer.Stop();
                    message.Text = text.Length == 0 ? "未识别到文字" : "";
                    HighlightTerms(box, search.Text);
                }
                else if (current == null) { timer.Stop(); message.Text = "记录已清理"; }
                else
                {
                    string statusText = ocrStatus == null ? null : ocrStatus();
                    message.Text = String.IsNullOrEmpty(statusText) ? "等待本机文字识别" : statusText;
                }
            };
            timer.Tick += delegate { sync(); };
            dialog.Disposed += delegate { timer.Dispose(); };
            if (clip.OcrText == null) timer.Start();
            sync();
            if (!String.IsNullOrWhiteSpace(clip.OcrText) && !String.IsNullOrWhiteSpace(search.Text) &&
                resultSearch.Row(clip.OcrText, String.IsNullOrWhiteSpace(clip.Name) ? clip.Text : clip.Name).SnippetMatches.Count > 0)
                tabs.SelectedTab = words;
            dialog.Shown += delegate { if (tabs.SelectedTab == words) box.Focus(); else tabs.Focus(); };
            tabs.SelectedIndexChanged += delegate { if (tabs.SelectedTab == words) box.Focus(); };
            return tabs;
        }

        private sealed class OcrBox : RichTextBox
        {
            internal Action CopySelection;
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == 0x0301 && CopySelection != null) { CopySelection(); return; }
                base.WndProc(ref m);
            }
            protected override bool ProcessCmdKey(ref Message m, Keys key)
            {
                if ((key == (Keys.Control | Keys.C) || key == (Keys.Control | Keys.Insert)) && CopySelection != null)
                { CopySelection(); return true; }
                return base.ProcessCmdKey(ref m, key);
            }
        }

        private static ListView MakeFileList(string[] paths)
        {
            var files = new ListView { View = View.Details, FullRowSelect = true, MultiSelect = false,
                HideSelection = false, VirtualMode = true, AccessibleName = "记录中的文件路径",
                HeaderStyle = ColumnHeaderStyle.Nonclickable, ShowItemToolTips = true };
            files.Columns.Add("名称", 175);
            files.Columns.Add("原路径", 425);
            files.RetrieveVirtualItem += delegate(object sender, RetrieveVirtualItemEventArgs e)
            {
                string path = paths[e.ItemIndex];
                e.Item = new ListViewItem(new string[] { FileName(path), path }) { ToolTipText = path };
            };
            files.VirtualListSize = paths.Length;
            int pathWidth = 0;
            Action resize = delegate
            {
                int nameWidth = Math.Min(220, Math.Max(90, files.ClientSize.Width / 3));
                files.Columns[0].Width = nameWidth;
                files.Columns[1].Width = Math.Max(pathWidth, files.ClientSize.Width - nameWidth - 4);
            };
            files.SizeChanged += delegate { resize(); };
            files.SelectedIndexChanged += delegate
            {
                if (files.SelectedIndices.Count == 0) return;
                // Make a selected long path horizontally scrollable without measuring the whole file list.
                string path = paths[files.SelectedIndices[0]];
                pathWidth = TextRenderer.MeasureText(path, files.Font, Size.Empty,
                    TextFormatFlags.SingleLine | TextFormatFlags.NoPrefix).Width + 12;
                resize();
            };
            return files;
        }

        private static void HighlightTerms(RichTextBox box, string query)
        {
            // RichEdit can normalize line endings. Its displayed text supplies the selection offsets.
            string source = box.Text;
            string[] words = query.Split((char[])null, StringSplitOptions.RemoveEmptyEntries);
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int first = Int32.MaxValue, firstLength = 0;
            foreach (string word in words)
            {
                if (!seen.Add(word)) continue;
                int index = source.IndexOf(word, StringComparison.OrdinalIgnoreCase);
                if (index < 0) continue; // This term may have matched just the favorite name.
                box.Select(index, word.Length);
                box.SelectionBackColor = SystemInformation.HighContrast ? SystemColors.Highlight : Color.PaleGoldenrod;
                box.SelectionColor = SystemInformation.HighContrast ? SystemColors.HighlightText : Color.Black;
                if (index < first || (index == first && word.Length > firstLength))
                {
                    first = index;
                    firstLength = word.Length;
                }
            }
            box.Select(first == Int32.MaxValue ? 0 : first, firstLength);
            box.ScrollToCaret();
        }

        private void DeleteSelection()
        {
            Clip clip = Selected;
            if (clip == null || MessageBox.Show(this, "确定要删除这条记录吗？", "删除记录",
                MessageBoxButtons.OKCancel, MessageBoxIcon.Question, MessageBoxDefaultButton.Button2) != DialogResult.OK)
                return;
            try { store.Delete(clip.Id); RefreshHistory(); }
            catch (Exception ex) { SetStatus("删除失败：" + ex.Message, true); }
        }

        protected override bool ProcessCmdKey(ref Message msg, Keys keyData)
        {
            if (search.Focused && search.Composing) return base.ProcessCmdKey(ref msg, keyData);
            if ((keyData & Keys.Modifiers) == Keys.Control && TryTakeNumber(keyData & Keys.KeyCode, (msg.LParam.ToInt64() & (1L << 30)) != 0))
                return true;
            if (keyData == Keys.Escape && !calendarOpen && !period.DroppedDown && !scope.DroppedDown && !kind.DroppedDown)
            {
                Hide();
                return true;
            }
            if (search.Focused && rows.Count > 0)
            {
                int current = list.SelectedIndices.Count == 0 ? 0 : list.SelectedIndices[0];
                if (keyData == Keys.Up || keyData == Keys.Down)
                {
                    int next = Math.Max(0, Math.Min(rows.Count - 1, current + (keyData == Keys.Down ? 1 : -1)));
                    list.SelectedIndices.Clear();
                    list.SelectedIndices.Add(next);
                    list.Items[next].Focused = true;
                    list.EnsureVisible(next);
                    return true;
                }
                if (keyData == Keys.Tab)
                {
                    list.Focus();
                    list.EnsureVisible(current);
                    return true;
                }
            }
            if (keyData == Keys.Enter && (search.Focused || list.Focused))
            {
                UseSelection();
                return true;
            }
            if (keyData == Keys.Space && list.Focused)
            {
                PreviewSelection();
                return true;
            }
            return base.ProcessCmdKey(ref msg, keyData);
        }

        internal bool TryTakeNumber(Keys key, bool isRepeat)
        {
            int index;
            if (key >= Keys.D1 && key <= Keys.D9) index = (int)key - (int)Keys.D1;
            else if (key >= Keys.NumPad1 && key <= Keys.NumPad9) index = (int)key - (int)Keys.NumPad1;
            else return false;
            if (!Visible || !Enabled || (!search.Focused && !list.Focused)) return false;
            if (!isRepeat && !search.Composing && CanTake() && index < rows.Count) UseClip(rows[index]);
            return true;
        }

        protected override void Dispose(bool disposing)
        {
            if (disposing)
            {
                thumbnailTimer.Stop();
                thumbnailTimer.Dispose();
                tips.Dispose();
                if (pasteQueue != null) pasteQueue.Changed -= RefreshQueue;
                thumbnails.Dispose();
            }
            base.Dispose(disposing);
            if (disposing)
            {
                rowHeight.Dispose();
                titleFont.Dispose();
            }
        }

        protected override void OnShown(EventArgs e)
        {
            base.OnShown(e);
            ResizeColumns();
        }

        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            base.OnFormClosing(e);
            if (e.CloseReason == CloseReason.UserClosing)
            {
                e.Cancel = true;
                Hide();
            }
        }

        // Let the IME commit or dismiss a composition before treating Enter or Esc as a panel command.
        private sealed class SearchBox : TextBox
        {
            public bool Composing { get; private set; }
            protected override void WndProc(ref Message m)
            {
                if (m.Msg == 0x010D) Composing = true; // WM_IME_STARTCOMPOSITION
                if (m.Msg == 0x010E) Composing = false; // WM_IME_ENDCOMPOSITION
                base.WndProc(ref m);
            }
        }
    }
}
