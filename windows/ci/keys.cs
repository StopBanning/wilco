// keys.cs: a window that counts the keys it gets, for stopkey.ps1 and whole.ps1, built on the runner with Windows' own
// csc.exe. Its title says how often Esc and F13 went down in it, so a test can tell whether a press reached the app in front.
using System;
using System.Windows.Forms;

class KeysWindow : Form
{
    int esc, f13;

    KeysWindow()
    {
        Width = 420;
        Height = 160;
        TopMost = true;
        StartPosition = FormStartPosition.Manual;
        Tell();
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == 0x0100)        // WM_KEYDOWN, the repeats of a held key too
        {
            if ((int)m.WParam == 0x1B) esc++;
            if ((int)m.WParam == 0x7C) f13++;
            Tell();
        }
        base.WndProc(ref m);
    }

    void Tell()
    {
        Text = "Wilco keys: Esc " + esc + ", F13 " + f13;
    }

    [STAThread]
    static void Main()
    {
        Application.Run(new KeysWindow());
    }
}
