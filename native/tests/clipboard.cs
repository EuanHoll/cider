// The Windows program of tests/clipboard.py: does with .NET's clipboard what each line it reads says, and answers
// in one line. Compiled by Windows' own csc.exe.

using System;
using System.Collections.Specialized;
using System.Drawing;
using System.IO;
using System.Text;
using System.Text.RegularExpressions;
using System.Windows.Forms;

static class Board {
    static void Html(string plain, string html) {
        string n = "\r\n", head = "Version:0.9" + n + "StartHTML:0000000105" + n +
                                  "EndHTML:" + (105 + html.Length).ToString("d10") + n + "StartFragment:0000000137" +
                                  n + "EndFragment:0000000147" + n;
        var d = new DataObject();
        d.SetText(plain);
        d.SetData("HTML Format", head + html);
        Clipboard.SetDataObject(d, true);
    }

    // It is UTF-8 on the clipboard; this .NET reads it in the old code page
    static string Html() {
        return Encoding.UTF8.GetString(Encoding.Default.GetBytes(Clipboard.GetText(TextDataFormat.Html)));
    }

    static string Do(string what, string with) {
        switch (what) {
        case "text": Clipboard.SetText(with.Replace("\\n", "\r\n")); return "";
        case "fat":
            Html("fat", "<html><body><!--StartFragment--><b>fat</b><!--EndFragment--></body></html>");
            return "";
        case "picture": {
            var b = new Bitmap(5, 4);
            b.SetPixel(1, 0, Color.FromArgb(255, 200, 100, 50));
            Clipboard.SetImage(b);
            return "";
        }
        case "files": {
            var l = new StringCollection();
            l.Add(@"C:\Windows\win.ini");
            l.Add(@"C:\Windows\notepad.exe");
            Clipboard.SetFileDropList(l);
            return "";
        }
        case "text?": return Clipboard.GetText().Replace("\r\n", "/");
        case "html?": {
            string h = Html();
            return Clipboard.GetText() + "|" + h.Substring(h.IndexOf("<html>"));
        }
        case "link?": return Clipboard.GetText() + "|" + Regex.Match(Html(), "<a .*</a>").Value;
        case "picture?": {
            var i = Clipboard.GetImage();
            var b = new Bitmap(i);
            return Clipboard.ContainsText() + "|" + i.Width + "x" + i.Height + "|" + b.GetPixel(1, 0).Name + "|" +
                   b.GetPixel(0, 1).Name + "|" + b.GetPixel(2, 1).Name;
        }
        case "png?": {
            var b = new Bitmap((Stream)Clipboard.GetDataObject().GetData("PNG"));
            return b.GetPixel(1, 0).Name + "|" + b.GetPixel(2, 1).A;
        }
        }
        return "what is " + what + "?";
    }

    [STAThread]
    static void Main() {
        var u = new UTF8Encoding(false);
        var i = new StreamReader(Console.OpenStandardInput(), u);
        var o = new StreamWriter(Console.OpenStandardOutput(), u) { AutoFlush = true };
        var w = new Control();
        w.CreateControl();
        // It answers messages while it waits for a line: who takes the clipboard from it asks it first, and Windows
        // waits 5 s for that answer
        var h = w.Handle;
        var reader = new System.Threading.Thread(() => {
            for (string l; (l = i.ReadLine()) != null;) {
                string[] p = l.Split(new[] { '\t' }, 2);
                string r = "";
                w.Invoke((Action)(() => {
                    try {
                        r = Do(p[0], p.Length > 1 ? p[1] : "");
                    } catch (Exception e) {
                        r = e.Message;
                    }
                }));
                o.WriteLine(r.Replace("\r", "").Replace("\n", " "));
            }
            Environment.Exit(0);
        });
        reader.Start();
        Application.Run();
    }
}
