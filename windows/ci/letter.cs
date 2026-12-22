// letter.cs: a letter with two small boxes above it, for smoke.ps1, built on the runner with Windows' own csc.exe.
// The boxes leave the keyboard in the letter when they are asked to take it, as the font size box of the Mac's
// TextEdit does (21 Dec 2026): "Font size" takes it when it is clicked, "Page" never does. Neither takes text set from
// outside, so what is typed for them goes wherever the keyboard is.
// The window's title says what is in the letter and the boxes, so the test can check it without asking vd.
using System;
using System.Drawing;
using System.Windows.Forms;

class SmallBox : TextBox
{
    const int WM_SETFOCUS = 0x0007, WM_SETTEXT = 0x000C, EM_REPLACESEL = 0x00C2, WM_LBUTTONDOWN = 0x0201;
    public Control Letter;
    public bool TakesClicks;
    public bool Ready;
    bool clicked;

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_LBUTTONDOWN) clicked = TakesClicks;
        if (Ready && (m.Msg == WM_SETTEXT || m.Msg == EM_REPLACESEL)) { m.Result = (IntPtr)1; return; }
        base.WndProc(ref m);
        if (Ready && m.Msg == WM_SETFOCUS && !clicked) Letter.Focus();
    }
}

class LetterWindow : Form
{
    const string Words = "Dear Sam, thank you for the flowers. They are lovely. Ann";
    readonly RichTextBox letter = new RichTextBox();
    readonly SmallBox size = new SmallBox(), page = new SmallBox();

    LetterWindow()
    {
        ClientSize = new Size(640, 420);
        StartPosition = FormStartPosition.CenterScreen;
        Small(size, "Font size", "12", 20);
        Small(page, "Page", "1", 260);
        letter.AccessibleName = "Letter";
        letter.HideSelection = false;
        letter.SetBounds(20, 70, 600, 330);
        letter.Text = Words;
        Controls.Add(letter);
        size.TakesClicks = true;
        letter.TextChanged += delegate { Tell(); };
        size.TextChanged += delegate { Tell(); };
        page.TextChanged += delegate { Tell(); };
        Shown += delegate { letter.Focus(); size.Ready = page.Ready = true; };
        Tell();
    }

    void Small(SmallBox box, string name, string text, int x)
    {
        Label label = new Label();
        label.Text = name;
        label.SetBounds(x, 24, 80, 24);
        box.AccessibleName = name;
        box.Letter = letter;
        box.Text = text;
        box.SetBounds(x + 90, 20, 100, 28);
        Controls.Add(label);
        Controls.Add(box);
    }

    void Tell()
    {
        Text = "Wilco letter: " + (letter.Text == Words ? "whole" : "CHANGED to \"" + letter.Text + "\"") + ", size " + size.Text + ", page " + page.Text;
    }

    [STAThread]
    static void Main()
    {
        Application.EnableVisualStyles();
        Application.Run(new LetterWindow());
    }
}
