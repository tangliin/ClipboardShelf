using System;
using System.Drawing;
using System.Windows.Forms;

namespace ClipboardShelf
{
    internal sealed class StorageOptions : FlowLayoutPanel
    {
        private sealed class Limit
        {
            internal long Bytes;
            public override string ToString() { return Bytes == 0 ? "不限" : FormatSize(Bytes); }
        }

        private readonly HistoryStore store;
        private readonly Label usage = new Label { AutoSize = true, AccessibleName = "当前存储占用" };
        private readonly ComboBox size = new ComboBox { DropDownStyle = ComboBoxStyle.DropDownList,
            Width = 112, AccessibleName = "容量上限" };

        internal StorageOptions(HistoryStore store, Func<bool> confirmTrim, Action changed, Label feedback)
        {
            this.store = store;
            AutoSize = true;
            AutoSizeMode = AutoSizeMode.GrowAndShrink;
            Margin = Padding.Empty;
            Dock = DockStyle.Fill;
            Controls.Add(usage);
            SetFlowBreak(usage, true);
            Controls.Add(new Label { Text = "容量上限", AutoSize = true, Anchor = AnchorStyles.Left });
            const long mib = 1024L * 1024;
            foreach (long value in new long[] { 0, 100 * mib, 500 * mib, 1024 * mib, 5 * 1024 * mib })
            {
                int index = size.Items.Add(new Limit { Bytes = value });
                if (value == store.MaxBytes) size.SelectedIndex = index;
            }
            if (size.SelectedIndex < 0) size.SelectedIndex = size.Items.Add(new Limit { Bytes = store.MaxBytes });
            var apply = new Button { Text = "应用上限", AutoSize = true };
            Controls.Add(size);
            Controls.Add(apply);
            SetFlowBreak(apply, true);
            Controls.Add(new Label { Text = "达到上限时从最早的普通记录开始清理，收藏始终保留。",
                MaximumSize = new Size(380, 0), AutoSize = true });
            apply.Click += delegate
            {
                long value = ((Limit)size.SelectedItem).Bytes;
                if (value != 0 && value < store.TotalBytes && value != store.MaxBytes && !confirmTrim()) return;
                try
                {
                    store.SetMaxBytes(value);
                    RefreshUsage();
                    changed();
                    feedback.Text = "容量上限已保存。";
                }
                catch (Exception ex) { feedback.Text = "无法应用容量上限：" + ex.Message; }
            };
            RefreshUsage();
        }

        internal static string FormatSize(long bytes)
        {
            if (bytes < 1024) return bytes + " B";
            double amount = bytes;
            foreach (string unit in new string[] { "KiB", "MiB", "GiB" })
            {
                amount /= 1024;
                if (amount < 1024 || unit == "GiB") return amount.ToString("0.#") + " " + unit;
            }
            return bytes.ToString();
        }

        internal void RefreshUsage()
        {
            usage.Text = "已用 " + FormatSize(store.TotalBytes) + "　·　原图 " + FormatSize(store.ImageBytes) +
                "　·　上限 " + (store.MaxBytes == 0 ? "不限" : FormatSize(store.MaxBytes)) +
                (store.MaxBytes > 0 && store.TotalBytes > store.MaxBytes ? "（收藏已超出上限）" : "");
        }
    }
}
