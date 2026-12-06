using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

// GPU Selector - frameless standalone app (WebView2, independent of any browser).
// Starts the panel server as a child process, hosts the UI, stops the server on close.
static class Program
{
    const int Port = 10300;
    static Process _server;
    static Mutex _mutex;

    [STAThread]
    static void Main()
    {
        bool first;
        _mutex = new Mutex(true, "GPUSelectorApp_SingleInstance", out first);
        if (!first) return;

        string root = Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location);
        Application.EnableVisualStyles();
        Application.SetCompatibleTextRenderingDefault(false);

        // Start the panel server (fresh session: the script drops any previous one).
        try
        {
            string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                @"System32\WindowsPowerShell\v1.0\powershell.exe");
            var psi = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(root, "GPUSelector.ps1") + "\" -NoBrowser");
            psi.WorkingDirectory = root;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            _server = Process.Start(psi);
        }
        catch (Exception ex) { MessageBox.Show("Could not start GPU Selector server:\n" + ex.Message, "GPU Selector"); return; }

        var form = new FramelessForm(root);
        Application.Run(form);

        try { if (_server != null && !_server.HasExited) _server.Kill(); } catch { }
        GC.KeepAlive(_mutex);
    }

    internal static bool WaitForServer(int seconds)
    {
        for (int i = 0; i < seconds * 2; i++)
        {
            try
            {
                var req = (HttpWebRequest)WebRequest.Create("http://127.0.0.1:" + Port + "/api/ping");
                req.Timeout = 3000;
                using (var resp = req.GetResponse()) { return true; }
            }
            catch { Thread.Sleep(500); }
        }
        return false;
    }
}

class FramelessForm : Form
{
    const int Border = 5;
    const int TitleH = 36;
    WebView2 _web;
    Panel _title;
    Point _dragOffset;
    bool _dragging;

    [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int val, int size);
    [DllImport("user32.dll")] static extern bool ReleaseCapture();
    [DllImport("user32.dll")] static extern int SendMessage(IntPtr hWnd, int msg, int wp, int lp);

    public FramelessForm(string root)
    {
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.CenterScreen;
        Width = 1280; Height = 860;
        MinimumSize = new Size(860, 560);
        BackColor = Color.FromArgb(14, 17, 22);
        Padding = new Padding(Border);
        Text = "GPU Selector";
        try { Icon = Icon.ExtractAssociatedIcon(System.Reflection.Assembly.GetExecutingAssembly().Location); } catch { }

        _title = new Panel { Dock = DockStyle.Top, Height = TitleH, BackColor = Color.FromArgb(22, 27, 34) };
        var lbl = new Label
        {
            Text = "GPU Selector",
            ForeColor = Color.FromArgb(230, 237, 243),
            Font = new Font("Segoe UI", 10f, FontStyle.Bold),
            AutoSize = false, Dock = DockStyle.Fill,
            TextAlign = ContentAlignment.MiddleLeft, Padding = new Padding(12, 0, 0, 0)
        };
        var sub = new Label
        {
            Text = "per-app GPU assignment",
            ForeColor = Color.FromArgb(139, 152, 169),
            Font = new Font("Segoe UI", 8.5f),
            AutoSize = false, Dock = DockStyle.Fill,
            TextAlign = ContentAlignment.MiddleRight, Padding = new Padding(0, 0, 96, 0)
        };
        var btnMin = TitleButton("\u2013", (s, e) => WindowState = FormWindowState.Minimized);
        var btnMax = TitleButton("\u25A1", (s, e) => WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized);
        var btnClose = TitleButton("\u2715", (s, e) => Close());
        btnClose.FlatAppearance.MouseOverBackColor = Color.FromArgb(190, 60, 60);
        _title.Controls.Add(lbl);
        _title.Controls.Add(sub);
        _title.Controls.Add(btnClose);
        _title.Controls.Add(btnMax);
        _title.Controls.Add(btnMin);
        foreach (Control c in new Control[] { _title, lbl, sub })
        {
            c.MouseDown += (s, e) => { if (e.Button == MouseButtons.Left) { _dragging = true; _dragOffset = e.Location; } };
            c.MouseMove += (s, e) => { if (_dragging) { var p = Control.MousePosition; p.Offset(-_dragOffset.X, -_dragOffset.Y); Location = p; } };
            c.MouseUp += (s, e) => _dragging = false;
            c.MouseDoubleClick += (s, e) => { if (e.Button == MouseButtons.Left) WindowState = WindowState == FormWindowState.Maximized ? FormWindowState.Normal : FormWindowState.Maximized; };
        }

        _web = new WebView2 { Dock = DockStyle.Fill };
        Controls.Add(_web);
        Controls.Add(_title);

        Shown += async (s, e) =>
        {
            try
            {
                int round = 2; // DWMWA_WINDOW_CORNER_PREFERENCE = round on Win11
                DwmSetWindowAttribute(Handle, 33, ref round, 4);
            }
            catch { }
            if (!Program.WaitForServer(20))
            {
                MessageBox.Show("GPU Selector server did not start on port " + 10300 + ".", "GPU Selector");
                Close(); return;
            }
            var env = await CoreWebView2Environment.CreateAsync(null, Path.Combine(root, "webview2-data"));
            await _web.EnsureCoreWebView2Async(env);
            _web.CoreWebView2.Settings.AreDefaultContextMenusEnabled = false;
            _web.CoreWebView2.Settings.AreDevToolsEnabled = false;
            _web.CoreWebView2.Settings.IsStatusBarEnabled = false;
            _web.CoreWebView2.Settings.IsZoomControlEnabled = false;
            _web.Source = new Uri("http://127.0.0.1:" + 10300 + "/");
        };
    }

    Button TitleButton(string text, EventHandler onClick)
    {
        var b = new Button
        {
            Text = text, Dock = DockStyle.Right, Width = 44,
            FlatStyle = FlatStyle.Flat,
            ForeColor = Color.FromArgb(200, 210, 220),
            BackColor = Color.FromArgb(22, 27, 34),
            Font = new Font("Segoe UI", 9f),
            TabStop = false
        };
        b.FlatAppearance.BorderSize = 0;
        b.FlatAppearance.MouseOverBackColor = Color.FromArgb(42, 51, 66);
        b.Click += onClick;
        return b;
    }

    protected override void WndProc(ref Message m)
    {
        const int WM_NCHITTEST = 0x84;
        if (m.Msg == WM_NCHITTEST && WindowState == FormWindowState.Normal)
        {
            base.WndProc(ref m);
            var p = PointToClient(new Point(m.LParam.ToInt32() & 0xFFFF, (m.LParam.ToInt32() >> 16) & 0xFFFF));
            bool left = p.X < Border, right = p.X >= ClientSize.Width - Border;
            bool top = p.Y < Border, bottom = p.Y >= ClientSize.Height - Border;
            int ht = 1; // HTCLIENT
            if (top && left) ht = 13; else if (top && right) ht = 14;
            else if (bottom && left) ht = 16; else if (bottom && right) ht = 17;
            else if (left) ht = 10; else if (right) ht = 11;
            else if (top) ht = 12; else if (bottom) ht = 15;
            if (ht != 1) { m.Result = (IntPtr)ht; return; }
        }
        base.WndProc(ref m);
    }
}