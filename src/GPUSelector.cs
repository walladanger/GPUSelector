using System;
using System.Diagnostics;
using System.IO;

// GPU Selector shim: runs the panel script hidden (it serves the UI and opens the browser).
static class Program
{
    static int Main(string[] args)
    {
        try
        {
            string root = Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location);
            string script = Path.Combine(root, "GPUSelector.ps1");
            string win = Environment.GetFolderPath(Environment.SpecialFolder.Windows);
            string ps = Path.Combine(win, @"System32\WindowsPowerShell\v1.0\powershell.exe");

            var psi = new ProcessStartInfo(ps);
            psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + script + "\"";
            psi.WorkingDirectory = root;
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.WindowStyle = ProcessWindowStyle.Hidden;
            Process.Start(psi);
            return 0;
        }
        catch (Exception ex)
        {
            try { File.AppendAllText(Path.Combine(Path.GetDirectoryName(System.Reflection.Assembly.GetExecutingAssembly().Location), "error.log"), DateTime.Now.ToString("s") + "  " + ex + Environment.NewLine); } catch { }
            return 1;
        }
    }
}