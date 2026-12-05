using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Text;
using System.Windows.Forms;

[assembly: AssemblyTitle("MCP Control")]
[assembly: AssemblyDescription("MCP Control - Desktop Commander MCP + supergateway + ngrok")]
[assembly: AssemblyProduct("MCP Control")]
[assembly: AssemblyVersion("3.0.0.0")]
[assembly: AssemblyFileVersion("3.0.0.0")]

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string ps1 = Path.Combine(dir, "MCPControl.ps1");
        if (!File.Exists(ps1))
        {
            MessageBox.Show("Не найден файл MCPControl.ps1 рядом с программой:\n" + ps1 +
                "\n\nMCPControl.exe должен лежать в одной папке с MCPControl.ps1.",
                "MCP Control", MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 1;
        }
        string ps = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),
            @"WindowsPowerShell\v1.0\powershell.exe");
        var sb = new StringBuilder("-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -STA -File \"" + ps1 + "\"");
        foreach (string a in args)
        {
            string v = a.Replace("\"", "");
            sb.Append(v.IndexOf(' ') >= 0 ? " \"" + v + "\"" : " " + v);
        }
        var psi = new ProcessStartInfo(ps, sb.ToString());
        psi.UseShellExecute = false;
        psi.CreateNoWindow = true;
        psi.WorkingDirectory = dir;
        try { Process.Start(psi); }
        catch (Exception e)
        {
            MessageBox.Show("Не удалось запустить PowerShell:\n" + e.Message, "MCP Control",
                MessageBoxButtons.OK, MessageBoxIcon.Error);
            return 2;
        }
        return 0;
    }
}
