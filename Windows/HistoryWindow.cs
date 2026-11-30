using System;
using System.Collections.Generic;
using System.Drawing;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal sealed class HistoryWindow : Form
    {
        private readonly HistoryStore store;
        private readonly Action<string> copy;
        private readonly Action settings;
        private readonly SearchBox search = new SearchBox();
        private readonly ComboBox scope = new ComboBox();
        private readonly ComboBox period = new ComboBox();
        private readonly ComboBox kind = new ComboBox();
        private readonly DateTimePicker start = new DateTimePicker();
        private readonly DateTimePicker end = new DateTimePicker();
        private readonly FlowLayoutPanel range = MakeRow();
        private readonly ListView list = new ListView();
        private readonly Label status = new Label();
        private readonly Button star = MakeButton("收藏");
        private readonly Button rename = MakeButton("命名");
        private readonly Button preview = MakeButton("全文预览");
        private readonly Button remove = MakeButton("删除");
        private readonly Button use = MakeButton("复制所选");
        private readonly CheckBox autoPaste = new CheckBox();
        private readonly Label pasteHelp = new Label();
        private const string PasteExplanation = "无法自动粘贴时，可在原输入框按 Ctrl+V。";
        private Func<bool> readAutoPaste;
        private Action<bool> changeAutoPaste;
        private bool syncingAutoPaste;
        private string nextPasteHint;
        private List<Clip> rows = new List<Clip>();
        private bool adjustingRange;
        private bool calendarOpen;

        public HistoryWindow(HistoryStore store, Action<string> copy, Action settings)
        {
            this.store = store;
            this.copy = copy;
            this.settings = settings;
            Text = "拾贴";
            Font = SystemFonts.MessageBoxFont;
            AutoScaleMode = AutoScaleMode.Font;
            AutoScaleDimensions = new SizeF(6F, 13F);
            ClientSize = new Size(710, 466);
            MinimumSize = new Size(570, 355);
            StartPosition = FormStartPosition.CenterScreen;
            ShowInTaskbar = false;

            var body = new TableLayoutPanel();
            body.Dock = DockStyle.Fill;
            body.Padding = new Padding(10);
            body.ColumnCount = 1;
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            body.RowCount = 8;
            for (int row = 0; row < body.RowCount; ++row)
                body.RowStyles.Add(row == 3 ? new RowStyle(SizeType.Percent, 100) : new RowStyle(SizeType.AutoSize));
            Controls.Add(body);

            var searchBar = new TableLayoutPanel();
            searchBar.AutoSize = true;
            searchBar.Dock = DockStyle.Top;
            searchBar.ColumnCount = 2;
            searchBar.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            searchBar.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            searchBar.Controls.Add(MakeLabel("搜索"), 0, 0);
            search.AccessibleName = "搜索内容或收藏名称";
            search.Dock = DockStyle.Fill;
            searchBar.Controls.Add(search, 1, 0);
            Button options = MakeButton("设置…");
            options.AccessibleName = "设置快捷键和保留天数";
            options.Click += delegate { this.settings(); RefreshHistory(); };
            searchBar.TabIndex = 0;
            body.Controls.Add(searchBar, 0, 0);

            var filters = MakeRow();
            filters.TabIndex = 3;
            SetupPicker(scope, "记录范围", "全部记录", "收藏夹");
            SetupPicker(period, "复制日期", "全部日期", "今天", "昨天", "近7天", "上周", "自定义日期");
            SetupPicker(kind, "内容类型", "全部类型", "文本", "链接");
            filters.Controls.AddRange(new Control[] { scope, period, kind });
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
            list.HeaderStyle = ColumnHeaderStyle.Nonclickable;
            list.FullRowSelect = true;
            list.MultiSelect = false;
            list.HideSelection = false;
            list.VirtualMode = true;
            list.Columns.Add("内容");
            list.Columns.Add("类型");
            list.Columns.Add("复制时间");
            list.RetrieveVirtualItem += RetrieveRow;
            list.SelectedIndexChanged += delegate { UpdateButtons(); };
            list.SizeChanged += delegate { ResizeColumns(); };
            list.MouseDoubleClick += delegate(object sender, MouseEventArgs e)
            {
                if (e.Button != MouseButtons.Left) return;
                ListViewItem hit = list.HitTest(e.Location).Item;
                if (hit != null && hit.Index >= 0 && hit.Index < rows.Count) UseClip(rows[hit.Index]);
            };
            body.Controls.Add(list, 0, 3);

            var actions = MakeRow();
            actions.TabIndex = 2;
            actions.Controls.AddRange(new Control[] { star, rename, preview, remove, use, options });
            star.Click += delegate { ToggleFavorite(); };
            rename.Click += delegate { RenameFavorite(); };
            preview.Click += delegate { PreviewSelection(); };
            remove.Click += delegate { DeleteSelection(); };
            use.Click += delegate { UseSelection(); };
            body.Controls.Add(actions, 0, 4);

            autoPaste.Text = "取用后粘贴到原输入框";
            autoPaste.AccessibleDescription = "回车、双击或点击按钮取用时生效。";
            autoPaste.AutoSize = true;
            autoPaste.TabIndex = 5;
            autoPaste.Visible = false;
            autoPaste.CheckedChanged += AutoPasteChanged;
            body.Controls.Add(autoPaste, 0, 5);
            pasteHelp.AutoSize = true;
            pasteHelp.Dock = DockStyle.Fill;
            pasteHelp.AccessibleName = "粘贴提示";
            pasteHelp.Text = PasteExplanation;
            pasteHelp.Visible = false;
            body.Controls.Add(pasteHelp, 0, 6);

            status.Dock = DockStyle.Fill;
            status.AutoSize = true;
            status.AccessibleName = "操作状态";
            status.Margin = new Padding(3, 4, 3, 2);
            body.Controls.Add(status, 0, 7);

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

        public void ConfigureAutoPaste(Func<bool> enabled, Action<bool> change)
        {
            readAutoPaste = enabled;
            changeAutoPaste = change;
            SyncAutoPaste();
            autoPaste.Visible = true;
            pasteHelp.Visible = true;
        }

        public void ShowPasteHint(string message)
        {
            if (IsDisposed) return;
            if (Visible) pasteHelp.Text = message;
            else nextPasteHint = message;
        }

        private void SyncAutoPaste()
        {
            syncingAutoPaste = true;
            try
            {
                autoPaste.Checked = readAutoPaste != null && readAutoPaste();
                use.Text = autoPaste.Checked ? "粘贴所选" : "复制所选";
            }
            finally { syncingAutoPaste = false; }
        }

        private void AutoPasteChanged(object sender, EventArgs e)
        {
            if (syncingAutoPaste || changeAutoPaste == null) return;
            pasteHelp.Text = PasteExplanation;
            try { changeAutoPaste(autoPaste.Checked); }
            catch (Exception ex) { pasteHelp.Text = "无法保存自动粘贴设置：" + ex.Message; }
            SyncAutoPaste();
            if (rows.Count > 0) ShowResultCount();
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
                pasteHelp.Text = nextPasteHint ?? PasteExplanation;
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

        private void LoadRows(bool preserve)
        {
            Clip selected = preserve ? Selected : null;
            int oldRow = selected == null ? 0 : list.SelectedIndices[0];
            DateTime? from, until;
            GetDateRange(out from, out until);
            try
            {
                List<Clip> next = store.Search(search.Text, from, until, scope.SelectedIndex == 1, kind.SelectedIndex);
                list.BeginUpdate();
                try
                {
                    list.SelectedIndices.Clear();
                    rows = next;
                    list.VirtualListSize = rows.Count;
                    if (rows.Count > 0)
                    {
                        int index = selected == null ? 0 : rows.FindIndex(delegate(Clip c) { return c.Id == selected.Id; });
                        if (index < 0) index = Math.Min(oldRow, rows.Count - 1);
                        list.SelectedIndices.Add(index);
                        list.Items[index].Focused = true;
                        if (!preserve) list.EnsureVisible(index);
                    }
                    list.Invalidate();
                }
                finally { list.EndUpdate(); }
                UpdateButtons();
                ShowResultCount();
            }
            catch (Exception ex)
            {
                list.SelectedIndices.Clear();
                rows.Clear();
                list.VirtualListSize = 0;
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
            string text = Excerpt(clip.Text, 240);
            string alias = String.IsNullOrEmpty(clip.Name) ? "" : Excerpt(clip.Name, 80) + " · ";
            string content = (clip.Favorite ? "★ " + alias : "") + text;
            e.Item = new ListViewItem(new string[] { content, clip.IsLink ? "链接" : "文本",
                clip.CopiedUtc.ToLocalTime().ToString("g") });
        }

        private static string Excerpt(string value, int limit)
        {
            string text = value ?? "";
            if (text.Length > limit)
            {
                if (Char.IsHighSurrogate(text[limit - 1])) limit--;
                text = text.Substring(0, limit) + "…";
            }
            return text.Replace("\r\n", " ↵ ").Replace("\r", " ↵ ").Replace("\n", " ↵ ").Replace('\t', ' ');
        }

        private void ResizeColumns()
        {
            if (list.Columns.Count < 3) return;
            int timeWidth = TextRenderer.MeasureText(DateTime.Now.ToString("g") + "    ", list.Font).Width;
            int kindWidth = TextRenderer.MeasureText("链接    ", list.Font).Width;
            list.Columns[2].Width = timeWidth;
            list.Columns[1].Width = kindWidth;
            list.Columns[0].Width = Math.Max(50, list.ClientSize.Width - timeWidth - kindWidth
                - SystemInformation.VerticalScrollBarWidth - 3);
        }

        private void UpdateButtons()
        {
            Clip clip = Selected;
            bool hasClip = clip != null;
            star.Enabled = preview.Enabled = remove.Enabled = use.Enabled = hasClip;
            rename.Enabled = hasClip && clip.Favorite;
            star.Text = rename.Enabled ? "取消收藏" : "收藏";
        }

        private void ShowResultCount()
        {
            string action = autoPaste.Checked ? "回车粘贴到原输入框。" : "回车复制。";
            SetStatus(rows.Count == 0 ? "没有匹配的记录。" :
                rows.Count + " 条记录　·　Tab 进入列表，空格预览，" + action, false);
        }

        private void SetStatus(string text, bool error)
        {
            status.ForeColor = error && !SystemInformation.HighContrast ? Color.Firebrick : SystemColors.ControlText;
            status.Text = text;
        }

        private void UseSelection()
        {
            Clip clip = Selected;
            if (clip != null) UseClip(clip);
        }

        private void UseClip(Clip clip)
        {
            Hide();
            try { copy(clip.Text); }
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
            using (var dialog = MakeDialog("全文预览", new Size(620, 375)))
            {
                dialog.MinimumSize = new Size(310, 200);
                var text = new RichTextBox { Dock = DockStyle.Fill, ReadOnly = true, DetectUrls = false,
                    BackColor = SystemColors.Window, Font = Font, HideSelection = false, AccessibleName = "记录全文" };
                text.Text = clip.Text;
                var close = MakeButton("关闭");
                close.DialogResult = DialogResult.Cancel;
                var buttons = MakeRow();
                buttons.Dock = DockStyle.Bottom;
                buttons.FlowDirection = FlowDirection.RightToLeft;
                buttons.Controls.Add(close);
                dialog.Controls.Add(text);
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
                string query = search.Text;
                dialog.Shown += delegate
                {
                    text.Focus();
                    HighlightTerms(text, query);
                };
                dialog.ShowDialog(this);
            }
            list.Focus();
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
            if (keyData == Keys.Escape && !calendarOpen && !period.DroppedDown && !scope.DroppedDown && !kind.DroppedDown)
            {
                Hide();
                return true;
            }
            if ((keyData == Keys.Down || keyData == Keys.Tab) && search.Focused && Selected != null)
            {
                list.Focus();
                list.EnsureVisible(list.SelectedIndices[0]);
                return true;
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
