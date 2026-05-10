using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Security.Principal;
using System.Text;
using System.Windows.Forms;

namespace CDriveCleanerGui
{
    static class Program
    {
        [STAThread]
        static void Main()
        {
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);

            if (!IsAdministrator())
            {
                try
                {
                    ProcessStartInfo psi = new ProcessStartInfo(Application.ExecutablePath);
                    psi.Verb = "runas";
                    psi.UseShellExecute = true;
                    Process.Start(psi);
                    return;
                }
                catch
                {
                    MessageBox.Show("未获得管理员权限，部分扫描和清理功能可能无法使用。", "权限提示", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                }
            }

            Application.Run(new MainForm());
        }

        static bool IsAdministrator()
        {
            try
            {
                WindowsIdentity identity = WindowsIdentity.GetCurrent();
                WindowsPrincipal principal = new WindowsPrincipal(identity);
                return principal.IsInRole(WindowsBuiltInRole.Administrator);
            }
            catch
            {
                return false;
            }
        }
    }

    public class MainForm : Form
    {
        readonly string baseDir;
        readonly string scriptPath;
        readonly string reportsDir;
        readonly TextBox outputBox;
        readonly ListView reportsList;
        readonly Label statusLabel;
        readonly TextBox inputBox;
        readonly Button sendButton;
        readonly Button stopButton;
        Process currentProcess;

        public MainForm()
        {
            baseDir = AppDomain.CurrentDomain.BaseDirectory.TrimEnd(Path.DirectorySeparatorChar);
            scriptPath = Path.Combine(baseDir, "Clean-CDrive.ps1");
            reportsDir = Path.Combine(baseDir, "reports");

            Text = "C盘深度空间分析与清理工具";
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(980, 640);
            Size = new Size(1120, 720);
            Font = new Font("Microsoft YaHei UI", 9F);

            TableLayoutPanel root = new TableLayoutPanel();
            root.Dock = DockStyle.Fill;
            root.ColumnCount = 2;
            root.RowCount = 3;
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Absolute, 280));
            root.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
            root.RowStyles.Add(new RowStyle(SizeType.Percent, 100));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 42));
            root.RowStyles.Add(new RowStyle(SizeType.Absolute, 28));
            Controls.Add(root);

            FlowLayoutPanel actions = new FlowLayoutPanel();
            actions.Dock = DockStyle.Fill;
            actions.FlowDirection = FlowDirection.TopDown;
            actions.WrapContents = false;
            actions.Padding = new Padding(12);
            actions.BackColor = Color.FromArgb(245, 247, 250);
            root.Controls.Add(actions, 0, 0);

            Label title = new Label();
            title.Text = "C盘深度空间分析与清理工具";
            title.Font = new Font(Font.FontFamily, 12F, FontStyle.Bold);
            title.AutoSize = false;
            title.Width = 240;
            title.Height = 42;
            actions.Controls.Add(title);

            AddButton(actions, "常规安全清理", delegate { RunModeSession("SafeClean", ""); });
            AddButton(actions, "扫描 C盘目录占用排行", delegate { RunModeSession("FolderScan", "-NoExpand"); });
            AddButton(actions, "扫描 C盘大文件排行", delegate { RunModeSession("LargeFileScan", ""); });
            AddButton(actions, "扫描已安装软件列表", delegate { RunModeSession("AppsScan", ""); });
            AddButton(actions, "生成完整空间分析报告", delegate { RunModeSession("Report", ""); });
            AddSpacer(actions, 8);
            AddButton(actions, "交互式删除指定文件夹", delegate { RunDeleteFolderSession(); });
            AddButton(actions, "交互式删除指定大文件", delegate { RunModeSession("DeleteFile", ""); });
            AddButton(actions, "交互式卸载指定软件", delegate { RunModeSession("Uninstall", ""); });
            AddButton(actions, "打开系统清理入口", delegate { RunModeSession("System", ""); });
            AddSpacer(actions, 8);
            AddButton(actions, "打开 reports 文件夹", delegate { OpenReportsFolder(); });
            AddButton(actions, "刷新报告列表", delegate { RefreshReports(); });
            AddButton(actions, "打开完整菜单（界面内）", delegate { RunModeSession("Menu", ""); });

            SplitContainer split = new SplitContainer();
            split.Dock = DockStyle.Fill;
            split.Orientation = Orientation.Horizontal;
            split.SplitterDistance = 430;
            root.Controls.Add(split, 1, 0);

            Panel inputPanel = new Panel();
            inputPanel.Dock = DockStyle.Fill;
            inputPanel.Padding = new Padding(8, 6, 8, 4);
            root.Controls.Add(inputPanel, 1, 1);

            sendButton = new Button();
            sendButton.Text = "发送输入";
            sendButton.Dock = DockStyle.Right;
            sendButton.Width = 90;
            sendButton.Enabled = false;
            sendButton.Click += delegate { SendInputToProcess(); };
            inputPanel.Controls.Add(sendButton);

            stopButton = new Button();
            stopButton.Text = "停止";
            stopButton.Dock = DockStyle.Right;
            stopButton.Width = 70;
            stopButton.Enabled = false;
            stopButton.Click += delegate { StopCurrentProcess(); };
            inputPanel.Controls.Add(stopButton);

            inputBox = new TextBox();
            inputBox.Dock = DockStyle.Fill;
            inputBox.Enabled = false;
            inputBox.KeyDown += delegate(object sender, KeyEventArgs e)
            {
                if (e.KeyCode == Keys.Enter)
                {
                    SendInputToProcess();
                    e.SuppressKeyPress = true;
                }
            };
            inputPanel.Controls.Add(inputBox);

            outputBox = new TextBox();
            outputBox.Dock = DockStyle.Fill;
            outputBox.Multiline = true;
            outputBox.ScrollBars = ScrollBars.Both;
            outputBox.ReadOnly = true;
            outputBox.WordWrap = false;
            outputBox.BackColor = Color.White;
            outputBox.Font = new Font("Consolas", 9F);
            split.Panel1.Controls.Add(outputBox);

            Panel reportsPanel = new Panel();
            reportsPanel.Dock = DockStyle.Fill;
            split.Panel2.Controls.Add(reportsPanel);

            Label reportTitle = new Label();
            reportTitle.Text = "扫描报告（双击打开）";
            reportTitle.Dock = DockStyle.Top;
            reportTitle.Height = 26;
            reportTitle.Font = new Font(Font.FontFamily, 10F, FontStyle.Bold);
            reportsPanel.Controls.Add(reportTitle);

            reportsList = new ListView();
            reportsList.Dock = DockStyle.Fill;
            reportsList.View = View.Details;
            reportsList.FullRowSelect = true;
            reportsList.GridLines = true;
            reportsList.Columns.Add("报告文件", 360);
            reportsList.Columns.Add("生成时间", 160);
            reportsList.Columns.Add("大小", 90);
            reportsList.DoubleClick += delegate { OpenSelectedReport(); };
            reportsPanel.Controls.Add(reportsList);
            reportsList.BringToFront();

            statusLabel = new Label();
            statusLabel.Dock = DockStyle.Fill;
            statusLabel.TextAlign = ContentAlignment.MiddleLeft;
            statusLabel.Padding = new Padding(10, 0, 0, 0);
            root.SetColumnSpan(statusLabel, 2);
            root.Controls.Add(statusLabel, 0, 2);

            if (!File.Exists(scriptPath))
            {
                MessageBox.Show("找不到 Clean-CDrive.ps1，请确认 exe 与 ps1 在同一目录。", "文件缺失", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }

            Directory.CreateDirectory(reportsDir);
            AppendOutput("提示：所有功能都在本界面内运行。需要交互时，在下方输入框输入序号、Y/N 或 DELETE，然后点击“发送输入”。");
            RefreshReports();
        }

        void AddButton(FlowLayoutPanel panel, string text, EventHandler handler)
        {
            Button btn = new Button();
            btn.Text = text;
            btn.Width = 240;
            btn.Height = 36;
            btn.Margin = new Padding(0, 4, 0, 4);
            btn.Click += handler;
            panel.Controls.Add(btn);
        }

        void AddSpacer(FlowLayoutPanel panel, int height)
        {
            Label spacer = new Label();
            spacer.Width = 240;
            spacer.Height = height;
            panel.Controls.Add(spacer);
        }

        void RunModeSession(string mode, string extraArgs)
        {
            if (!File.Exists(scriptPath))
            {
                MessageBox.Show("找不到 Clean-CDrive.ps1。", "错误", MessageBoxButtons.OK, MessageBoxIcon.Error);
                return;
            }
            if (currentProcess != null && !currentProcess.HasExited)
            {
                MessageBox.Show("已有任务正在运行，请先等待完成或点击停止。", "任务运行中", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }

            outputBox.Clear();
            SetStatus("正在运行：" + mode);
            AppendOutput("开始执行：" + mode);
            AppendOutput("如出现提示，请在窗口底部输入框输入内容并发送。");

            try
            {
                ProcessStartInfo psi = CreatePowerShellStartInfo("-File \"" + scriptPath + "\" -Mode " + mode + " " + extraArgs);
                psi.UseShellExecute = false;
                psi.RedirectStandardOutput = true;
                psi.RedirectStandardError = true;
                psi.RedirectStandardInput = true;
                psi.CreateNoWindow = true;
                psi.StandardOutputEncoding = Encoding.UTF8;
                psi.StandardErrorEncoding = Encoding.UTF8;

                Process proc = new Process();
                proc.StartInfo = psi;
                proc.EnableRaisingEvents = true;
                proc.OutputDataReceived += delegate(object sender, DataReceivedEventArgs e) { if (e.Data != null) BeginInvoke(new Action(delegate { AppendOutput(e.Data); })); };
                proc.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e) { if (e.Data != null) BeginInvoke(new Action(delegate { AppendOutput("[ERR] " + e.Data); })); };
                proc.Exited += delegate
                {
                    BeginInvoke(new Action(delegate
                    {
                        AppendOutput("执行结束，退出码：" + proc.ExitCode);
                        SetStatus("完成：" + mode);
                        inputBox.Enabled = false;
                        sendButton.Enabled = false;
                        stopButton.Enabled = false;
                        RefreshReports();
                        currentProcess = null;
                        proc.Dispose();
                    }));
                };
                proc.Start();
                currentProcess = proc;
                inputBox.Enabled = true;
                sendButton.Enabled = true;
                stopButton.Enabled = true;
                inputBox.Focus();
                proc.BeginOutputReadLine();
                proc.BeginErrorReadLine();
            }
            catch (Exception ex)
            {
                AppendOutput("执行失败：" + ex.Message);
                SetStatus("执行失败");
            }
        }

        void RunDeleteFolderSession()
        {
            string latest = GetLatestReport("folder-size-*.txt");
            if (!String.IsNullOrEmpty(latest))
            {
                DialogResult reuse = MessageBox.Show(
                    "检测到最近的目录扫描报告：\r\n" + Path.GetFileName(latest) + "\r\n生成时间：" + File.GetLastWriteTime(latest).ToString("yyyy-MM-dd HH:mm:ss") + "\r\n\r\n是否直接复用该报告进入删除选择？\r\n选择“否”将重新扫描。",
                    "复用扫描结果",
                    MessageBoxButtons.YesNo,
                    MessageBoxIcon.Question);

                if (reuse == DialogResult.Yes)
                {
                    RunModeSession("DeleteFolder", "-FolderReport \"" + latest + "\"");
                    return;
                }
            }

            RunModeSession("DeleteFolder", "");
        }

        string GetLatestReport(string pattern)
        {
            if (!Directory.Exists(reportsDir)) return null;
            FileInfo[] files = new DirectoryInfo(reportsDir).GetFiles(pattern);
            if (files.Length == 0) return null;
            Array.Sort(files, delegate(FileInfo a, FileInfo b) { return b.LastWriteTime.CompareTo(a.LastWriteTime); });
            return files[0].FullName;
        }

        void SendInputToProcess()
        {
            if (currentProcess == null || currentProcess.HasExited) return;
            string text = inputBox.Text;
            try
            {
                currentProcess.StandardInput.WriteLine(text);
                AppendOutput("> " + text);
                inputBox.Clear();
                inputBox.Focus();
            }
            catch (Exception ex)
            {
                AppendOutput("发送输入失败：" + ex.Message);
            }
        }

        ProcessStartInfo CreatePowerShellStartInfo(string arguments)
        {
            ProcessStartInfo psi = new ProcessStartInfo();
            psi.FileName = "powershell.exe";
            psi.WorkingDirectory = baseDir;
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass " + arguments;
            return psi;
        }

        void StopCurrentProcess()
        {
            if (currentProcess == null || currentProcess.HasExited) return;
            DialogResult result = MessageBox.Show("确定要停止当前任务吗？", "停止任务", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (result != DialogResult.Yes) return;
            try
            {
                currentProcess.Kill();
                AppendOutput("已请求停止当前任务。");
                SetStatus("已停止");
            }
            catch (Exception ex)
            {
                AppendOutput("停止失败：" + ex.Message);
            }
        }

        void RefreshReports()
        {
            reportsList.Items.Clear();
            if (!Directory.Exists(reportsDir)) return;
            DirectoryInfo dir = new DirectoryInfo(reportsDir);
            FileInfo[] files = dir.GetFiles("*.*");
            Array.Sort(files, delegate(FileInfo a, FileInfo b) { return b.LastWriteTime.CompareTo(a.LastWriteTime); });
            foreach (FileInfo file in files)
            {
                if (file.Extension.Equals(".txt", StringComparison.OrdinalIgnoreCase) ||
                    file.Extension.Equals(".html", StringComparison.OrdinalIgnoreCase))
                {
                    ListViewItem item = new ListViewItem(file.Name);
                    item.SubItems.Add(file.LastWriteTime.ToString("yyyy-MM-dd HH:mm:ss"));
                    item.SubItems.Add(FormatFileSize(file.Length));
                    item.Tag = file.FullName;
                    reportsList.Items.Add(item);
                }
            }
        }

        void OpenSelectedReport()
        {
            if (reportsList.SelectedItems.Count == 0) return;
            string path = reportsList.SelectedItems[0].Tag as string;
            if (String.IsNullOrEmpty(path)) return;
            try
            {
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            }
            catch (Exception ex)
            {
                MessageBox.Show("打开报告失败：" + ex.Message, "错误", MessageBoxButtons.OK, MessageBoxIcon.Error);
            }
        }

        void OpenReportsFolder()
        {
            Directory.CreateDirectory(reportsDir);
            Process.Start(new ProcessStartInfo(reportsDir) { UseShellExecute = true });
        }

        void AppendOutput(string text)
        {
            outputBox.AppendText(text + Environment.NewLine);
        }

        void SetStatus(string text)
        {
            statusLabel.Text = DateTime.Now.ToString("HH:mm:ss") + "  " + text;
        }

        string FormatFileSize(long bytes)
        {
            if (bytes >= 1024L * 1024L) return (bytes / 1024.0 / 1024.0).ToString("N2") + " MB";
            if (bytes >= 1024L) return (bytes / 1024.0).ToString("N2") + " KB";
            return bytes + " B";
        }
    }
}
