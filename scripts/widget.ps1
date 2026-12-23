# dsh-screenshot-cam - persistent native camera widget.
#
# A borderless, topmost, per-pixel-alpha layered window drawn with GDI+:
#   - right pill: camera icon + caption; a plain click asks the DSH host to
#     take a screenshot by dropping -ModeDir\trigger, then hides itself;
#   - hold and drag: move the widget anywhere on the desktop (even outside the
#     DSH window); the position is remembered in -ModeDir\pos.txt;
#   - hover over the widget for ~2s: a red "stop" pill slides out on the left;
#     clicking it ends screenshot mode and closes the widget;
#   - while a screenshot runs the widget stays hidden (so it never shows up in
#     the captured frame) and reappears as soon as the host writes
#     -ModeDir\done; a trigger nobody claims within ~6s is withdrawn and the
#     widget reappears on its own (safety net when the DSH page is gone);
#   - exits when -ModeDir\stop exists or the DSH process is gone.
#
# ASCII-only on purpose: Windows PowerShell 5.1 misreads BOM-less UTF-8 scripts
# with non-ASCII text. Chinese captions live as \uXXXX escapes in C# strings.
param(
  [Parameter(Mandatory = $true)][string]$ModeDir,
  [int]$ParentPid = 0,
  [int]$X = 0,
  [int]$Y = 0,
  [string]$Log = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not ('DshShotCamWidget' -as [type])) {
  Add-Type -ReferencedAssemblies 'System.dll', 'System.Core.dll', 'System.Drawing.dll', 'System.Windows.Forms.dll' -TypeDefinition @'
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.Drawing.Text;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public class DshShotCamWidget : Form
{
  [StructLayout(LayoutKind.Sequential)]
  struct POINT { public int X; public int Y; }

  [StructLayout(LayoutKind.Sequential)]
  struct SIZE { public int W; public int H; }

  [StructLayout(LayoutKind.Sequential, Pack = 1)]
  struct BLENDFUNCTION { public byte BlendOp; public byte BlendFlags; public byte SourceConstantAlpha; public byte AlphaFormat; }

  [DllImport("user32.dll")]
  static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst, ref POINT pptDst, ref SIZE psize, IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int dwFlags);
  [DllImport("user32.dll")]
  static extern IntPtr GetDC(IntPtr hWnd);
  [DllImport("user32.dll")]
  static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
  [DllImport("gdi32.dll")]
  static extern IntPtr CreateCompatibleDC(IntPtr hDC);
  [DllImport("gdi32.dll")]
  static extern bool DeleteDC(IntPtr hdc);
  [DllImport("gdi32.dll")]
  static extern IntPtr SelectObject(IntPtr hDC, IntPtr hObject);
  [DllImport("gdi32.dll")]
  static extern bool DeleteObject(IntPtr hObject);
  [DllImport("user32.dll")]
  static extern bool SetProcessDPIAware();
  [DllImport("user32.dll")]
  static extern bool SetProcessDpiAwarenessContext(IntPtr value);
  [DllImport("user32.dll")]
  static extern uint GetDpiForSystem();
  [DllImport("gdi32.dll")]
  static extern int GetDeviceCaps(IntPtr hdc, int index);
  [DllImport("user32.dll")]
  static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

  // Geometry in DIPs; multiplied by the system DPI scale when drawn / positioned.
  const int CAM_W = 66;
  const int CAM_H = 80;
  const int STOP_W = 98;
  const int STOP_H = 38;
  const int GAP = 9;
  const int TOTAL_W = STOP_W + GAP + CAM_W;
  const int RADIUS_CAM = 17;
  const int RADIUS_STOP = 19;
  const int MARGIN = 8;
  const int HOVER_TICKS = 20;    // 20 * 100ms = 2.0s of hovering expands the stop pill
  const int COLLAPSE_TICKS = 9;  // 0.9s outside collapses it again
  const int RESULT_CHECK_MS = 120;
  const int SNIP_CLAIM_MS = 6000;   // unclaimed trigger: withdraw and reappear
  const int SNIP_SAFETY_MS = 150000;
  const uint SWP_NOACTIVATE = 0x0010;
  const uint SWP_SHOWWINDOW = 0x0040;
  const int HWND_TOPMOST = -1;

  readonly string modeDir;
  readonly int dshPid;
  readonly string logPath;
  readonly string outDirPath;
  readonly string stopPath;
  readonly string posPath;
  readonly string triggerPath;
  readonly string donePath;
  readonly float scale;
  readonly Font fontCaption;
  readonly Font fontStop;
  readonly Timer hoverTimer;
  readonly Timer snipTimer;

  int wx, wy, ww, wh;
  bool expanded, snipRunning, dragging, moved, closing;
  int insideTicks, outsideTicks, downRegion, aliveTicks, snipTicks;
  Point downCursor, downWin;

  public static void EnableDpi()
  {
    // Prefer per-monitor-v2; fall back to system aware; ignore if the parent
    // already imposed an awareness context (the process inherits it).
    try { if (SetProcessDpiAwarenessContext(new IntPtr(-4))) return; } catch { }
    try { SetProcessDPIAware(); } catch { }
  }

  static float DetectScale()
  {
    float s = 0f;
    try
    {
      uint dpi = GetDpiForSystem();
      if (dpi >= 72) s = dpi / 96f;
    }
    catch { }
    if (s <= 0f)
    {
      try
      {
        IntPtr dc = GetDC(IntPtr.Zero);
        if (dc != IntPtr.Zero)
        {
          int dpi = GetDeviceCaps(dc, 88); // LOGPIXELSX
          ReleaseDC(IntPtr.Zero, dc);
          if (dpi >= 72) s = dpi / 96f;
        }
      }
      catch { }
    }
    if (s < 1f) s = 1f;
    return s;
  }

  public DshShotCamWidget(string modeDir, int parentPid, int x, int y, string logPath)
  {
    this.modeDir = modeDir;
    this.dshPid = parentPid;
    this.logPath = logPath ?? "";
    this.outDirPath = Path.Combine(modeDir, "outdir.txt");
    this.stopPath = Path.Combine(modeDir, "stop");
    this.posPath = Path.Combine(modeDir, "pos.txt");
    this.triggerPath = Path.Combine(modeDir, "trigger");
    this.donePath = Path.Combine(modeDir, "done");

    scale = DetectScale();

    FormBorderStyle = FormBorderStyle.None;
    ShowInTaskbar = false;
    TopMost = true;
    StartPosition = FormStartPosition.Manual;
    AutoScaleMode = AutoScaleMode.None;
    Text = "DSH screenshot camera";

    fontCaption = new Font("Microsoft YaHei UI", Px(12f), FontStyle.Regular, GraphicsUnit.Pixel);
    fontStop = new Font("Microsoft YaHei UI", Px(13f), FontStyle.Bold, GraphicsUnit.Pixel);

    ww = Px(CAM_W);
    wh = Px(CAM_H);

    bool restored = false;
    try
    {
      if (File.Exists(posPath))
      {
        string[] parts = File.ReadAllText(posPath).Trim().Split(',');
        int px, py;
        if (parts.Length == 2 && int.TryParse(parts[0].Trim(), out px) && int.TryParse(parts[1].Trim(), out py))
        {
          wx = px;
          wy = py;
          restored = true;
        }
      }
    }
    catch { }
    if (!restored)
    {
      wx = (int)Math.Round(x * scale);
      wy = (int)Math.Round(y * scale);
    }
    Location = new Point(wx, wy);
    Size = new Size(ww, wh);
    ClampToScreen();

    hoverTimer = new Timer();
    hoverTimer.Interval = 100;
    hoverTimer.Tick += OnHoverTick;
    hoverTimer.Start();

    snipTimer = new Timer();
    snipTimer.Interval = RESULT_CHECK_MS;
    snipTimer.Tick += OnSnipTick;
  }

  protected override CreateParams CreateParams
  {
    get
    {
      CreateParams cp = base.CreateParams;
      cp.ExStyle |= 0x00080000; // WS_EX_LAYERED
      cp.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
      cp.ExStyle |= 0x00000080; // WS_EX_TOOLWINDOW
      cp.ExStyle |= 0x00000008; // WS_EX_TOPMOST
      return cp;
    }
  }

  protected override bool ShowWithoutActivation
  {
    get { return true; }
  }

  protected override void WndProc(ref Message m)
  {
    // Never steal focus from DSH when the widget is pressed.
    if (m.Msg == 0x0021) { m.Result = new IntPtr(3); return; } // WM_MOUSEACTIVATE -> MA_NOACTIVATE
    base.WndProc(ref m);
  }

  protected override void OnShown(EventArgs e)
  {
    base.OnShown(e);
    RaiseTopMost();
    Render();
  }

  int Px(double dip)
  {
    return (int)Math.Round(dip * scale);
  }

  void Trace(string message)
  {
    if (logPath.Length == 0) return;
    try
    {
      File.AppendAllText(logPath, DateTime.Now.ToString("HH:mm:ss.fff") + " " + message + "\r\n");
    }
    catch { }
  }

  void RaiseTopMost()
  {
    if (!IsHandleCreated) return;
    SetWindowPos(Handle, new IntPtr(HWND_TOPMOST), 0, 0, 0, 0, SWP_NOACTIVATE | SWP_SHOWWINDOW | 0x0001 | 0x0002);
  }

  void ClampToScreen()
  {
    Rectangle vs = SystemInformation.VirtualScreen;
    int m = Px(MARGIN);
    if (wx + ww > vs.Right - m) wx = vs.Right - m - ww;
    if (wx < vs.Left + m) wx = vs.Left + m;
    if (wy + wh > vs.Bottom - m) wy = vs.Bottom - m - wh;
    if (wy < vs.Top + m) wy = vs.Top + m;
  }

  static GraphicsPath RoundRect(RectangleF r, float radius)
  {
    GraphicsPath p = new GraphicsPath();
    float d = radius * 2f;
    if (d <= 0.5f)
    {
      p.AddRectangle(r);
      return p;
    }
    if (d > r.Width) d = r.Width;
    if (d > r.Height) d = r.Height;
    p.AddArc(r.X, r.Y, d, d, 180, 90);
    p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
    p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
    p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
    p.CloseFigure();
    return p;
  }

  void Render()
  {
    try
    {
      RenderInner();
    }
    catch (Exception ex)
    {
      Trace("render failed: " + ex.ToString());
    }
  }

  void RenderInner()
  {
    if (!IsHandleCreated) return;
    int w = ww;
    int h = wh;
    if (w <= 0 || h <= 0) return;
    using (Bitmap bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb))
    using (Graphics g = Graphics.FromImage(bmp))
    {
      g.SmoothingMode = SmoothingMode.AntiAlias;
      g.PixelOffsetMode = PixelOffsetMode.HighQuality;
      g.TextRenderingHint = TextRenderingHint.AntiAliasGridFit;
      g.Clear(Color.Transparent);

      int camX = expanded ? Px(TOTAL_W - CAM_W) : 0;
      if (expanded)
      {
        int stopY = Px((CAM_H - STOP_H) / 2f);
        DrawStopPill(g, 0, stopY);
      }
      DrawCameraPill(g, camX, 0);

      IntPtr screenDc = GetDC(IntPtr.Zero);
      IntPtr memDc = CreateCompatibleDC(screenDc);
      IntPtr hBitmap = bmp.GetHbitmap(Color.FromArgb(0));
      IntPtr old = SelectObject(memDc, hBitmap);

      POINT dst = new POINT();
      dst.X = wx;
      dst.Y = wy;
      SIZE size = new SIZE();
      size.W = w;
      size.H = h;
      POINT src = new POINT();
      src.X = 0;
      src.Y = 0;
      BLENDFUNCTION blend = new BLENDFUNCTION();
      blend.BlendOp = 0;
      blend.BlendFlags = 0;
      blend.SourceConstantAlpha = 255;
      blend.AlphaFormat = 1;

      UpdateLayeredWindow(Handle, screenDc, ref dst, ref size, memDc, ref src, 0, ref blend, 2);

      SelectObject(memDc, old);
      DeleteObject(hBitmap);
      DeleteDC(memDc);
      ReleaseDC(IntPtr.Zero, screenDc);
      Trace("render w=" + w + " h=" + h + " at " + wx + "," + wy);
    }
  }

  void DrawCameraPill(Graphics g, int ox, int oy)
  {
    float w = Px(CAM_W);
    float h = Px(CAM_H);
    RectangleF r = new RectangleF(ox, oy, w, h);
    float lw = Math.Max(1f, scale);
    using (GraphicsPath path = RoundRect(r, Px(RADIUS_CAM)))
    using (SolidBrush bg = new SolidBrush(Color.FromArgb(243, 32, 35, 41)))
    using (Pen border = new Pen(Color.FromArgb(52, 255, 255, 255), lw))
    {
      g.FillPath(bg, path);
      g.DrawPath(border, path);
    }

    float cx = ox + Px(CAM_W / 2f);
    float cy = oy + Px(31f);
    float penW = Math.Max(1.4f, Px(1.7f));
    using (Pen pen = new Pen(Color.FromArgb(246, 244, 246, 249), penW))
    using (SolidBrush fill = new SolidBrush(Color.FromArgb(243, 32, 35, 41)))
    using (SolidBrush solid = new SolidBrush(Color.FromArgb(246, 244, 246, 249)))
    {
      pen.LineJoin = LineJoin.Round;
      pen.StartCap = LineCap.Round;
      pen.EndCap = LineCap.Round;

      RectangleF body = new RectangleF(cx - Px(12.4f), cy - Px(7.2f), Px(24.8f), Px(17.8f));
      using (GraphicsPath bp = RoundRect(body, Px(4.2f)))
      {
        g.DrawPath(pen, bp);
      }

      // Top viewfinder bump: cover the body stroke inside it, then stroke its outline.
      float by = cy - Px(11.4f);
      PointF[] bumpPts = new PointF[]
      {
        new PointF(cx - Px(6.2f), cy - Px(6.9f)),
        new PointF(cx - Px(3.9f), by + Px(1.4f)),
        new PointF(cx - Px(2.6f), by),
        new PointF(cx + Px(2.6f), by),
        new PointF(cx + Px(3.9f), by + Px(1.4f)),
        new PointF(cx + Px(6.2f), cy - Px(6.9f)),
      };
      using (GraphicsPath bump = new GraphicsPath())
      {
        bump.AddLines(bumpPts);
        using (Pen cover = new Pen(Color.FromArgb(243, 32, 35, 41), Px(3.4f)))
        {
          cover.LineJoin = LineJoin.Round;
          g.DrawPath(cover, bump);
        }
        g.DrawPath(pen, bump);
      }

      float lens = Px(11.4f);
      g.DrawEllipse(pen, cx - lens / 2f, cy - lens / 2f + Px(1.6f), lens, lens);
      g.FillEllipse(solid, cx + Px(6.2f), cy - Px(4.4f), Px(2.3f), Px(2.3f));
    }

    string cap = "\u622A\u56FE";
    using (SolidBrush ink = new SolidBrush(Color.FromArgb(224, 255, 255, 255)))
    using (StringFormat sf = new StringFormat())
    {
      sf.Alignment = StringAlignment.Center;
      sf.LineAlignment = StringAlignment.Center;
      g.DrawString(cap, fontCaption, ink, new RectangleF(ox, oy + Px(51f), w, Px(19f)), sf);
    }
  }

  void DrawStopPill(Graphics g, int ox, int oy)
  {
    RectangleF r = new RectangleF(ox, oy, Px(STOP_W), Px(STOP_H));
    using (GraphicsPath path = RoundRect(r, Px(RADIUS_STOP)))
    using (SolidBrush bg = new SolidBrush(Color.FromArgb(247, 229, 72, 77)))
    {
      g.FillPath(bg, path);
    }
    float ix = ox + Px(15f);
    float iy = oy + Px((STOP_H - 12f) / 2f);
    using (GraphicsPath icon = RoundRect(new RectangleF(ix, iy, Px(12f), Px(12f)), Px(3f)))
    using (SolidBrush white = new SolidBrush(Color.FromArgb(252, 255, 255, 255)))
    {
      g.FillPath(white, icon);
    }
    string label = "\u505C\u6B62\u622A\u56FE";
    using (SolidBrush white = new SolidBrush(Color.FromArgb(252, 255, 255, 255)))
    using (StringFormat sf = new StringFormat())
    {
      sf.Alignment = StringAlignment.Near;
      sf.LineAlignment = StringAlignment.Center;
      sf.FormatFlags = StringFormatFlags.NoWrap;
      g.DrawString(label, fontStop, white, new RectangleF(ox + Px(34f), oy, Px(STOP_W - 38f), Px(STOP_H)), sf);
    }
  }

  void Expand()
  {
    if (expanded) return;
    expanded = true;
    insideTicks = 0;
    outsideTicks = 0;
    int right = wx + ww;
    ww = Px(TOTAL_W);
    wh = Px(CAM_H);
    wx = right - ww;
    ClampToScreen();
    Render();
  }

  void Collapse()
  {
    if (!expanded) return;
    expanded = false;
    insideTicks = 0;
    outsideTicks = 0;
    int right = wx + ww;
    ww = Px(CAM_W);
    wx = right - ww;
    ClampToScreen();
    Render();
  }

  void SavePos()
  {
    try { File.WriteAllText(posPath, wx.ToString() + "," + wy.ToString()); } catch { }
  }

  static bool ProcessExists(int pid)
  {
    if (pid <= 0) return true;
    try
    {
      using (Process p = Process.GetProcessById(pid))
      {
        return !p.HasExited;
      }
    }
    catch
    {
      return false;
    }
  }

  void OnHoverTick(object sender, EventArgs e)
  {
    if (closing) return;
    if (File.Exists(stopPath)) { CloseWidget(); return; }
    if (dragging || snipRunning || !Visible) return;

    aliveTicks++;
    if (aliveTicks >= 10)
    {
      aliveTicks = 0;
      if (dshPid > 0 && !ProcessExists(dshPid)) { CloseWidget(); return; }
    }

    Point p = Cursor.Position;
    Rectangle bounds = new Rectangle(wx, wy, ww, wh);
    if (bounds.Contains(p))
    {
      outsideTicks = 0;
      if (!expanded)
      {
        insideTicks++;
        if (insideTicks >= HOVER_TICKS) Expand();
      }
    }
    else
    {
      insideTicks = 0;
      if (expanded)
      {
        outsideTicks++;
        if (outsideTicks >= COLLAPSE_TICKS) Collapse();
      }
    }
  }

  protected override void OnMouseDown(MouseEventArgs e)
  {
    base.OnMouseDown(e);
    Trace("down button=" + e.Button.ToString() + " cursor=" + Cursor.Position.X + "," + Cursor.Position.Y + " win=" + wx + "," + wy + "," + ww + "x" + wh + " expanded=" + expanded);
    if (closing || snipRunning || e.Button != MouseButtons.Left) return;
    Point cur = Cursor.Position;
    int localX = cur.X - wx;
    if (expanded && localX < Px(STOP_W + GAP / 2f))
    {
      downRegion = 2;
      return;
    }
    downRegion = 1;
    dragging = true;
    moved = false;
    insideTicks = 0;
    downCursor = cur;
    downWin = new Point(wx, wy);
    Capture = true;
  }

  protected override void OnMouseMove(MouseEventArgs e)
  {
    base.OnMouseMove(e);
    if (!dragging) return;
    Point cur = Cursor.Position;
    int dx = cur.X - downCursor.X;
    int dy = cur.Y - downCursor.Y;
    if (!moved && (Math.Abs(dx) + Math.Abs(dy)) >= Math.Max(4, Px(4))) moved = true;
    if (!moved) return;
    wx = downWin.X + dx;
    wy = downWin.Y + dy;
    ClampToScreen();
    Render();
  }

  protected override void OnMouseUp(MouseEventArgs e)
  {
    base.OnMouseUp(e);
    Trace("up button=" + e.Button.ToString() + " region=" + downRegion + " moved=" + moved);
    if (downRegion == 0) return;
    int region = downRegion;
    downRegion = 0;
    bool wasMoved = moved;
    dragging = false;
    moved = false;
    Capture = false;

    if (region == 2)
    {
      Point cur = Cursor.Position;
      if (!expanded || (cur.X - wx) >= Px(STOP_W + GAP / 2f)) return;
      CloseWidget();
      return;
    }
    if (wasMoved)
    {
      SavePos();
      return;
    }
    StartSnip();
  }

  void StartSnip()
  {
    if (snipRunning) return;
    if (File.Exists(stopPath)) { CloseWidget(); return; }
    if (!File.Exists(outDirPath)) return;

    snipRunning = true;
    insideTicks = 0;
    outsideTicks = 0;
    dragging = false;
    downRegion = 0;

    // Collapse the red pill again (right edge stays put) before hiding.
    if (expanded)
    {
      int right = wx + ww;
      expanded = false;
      ww = Px(CAM_W);
      wx = right - ww;
      ClampToScreen();
    }
    Visible = false;

    try
    {
      if (File.Exists(donePath)) File.Delete(donePath);
      File.WriteAllText(triggerPath, DateTime.UtcNow.Ticks.ToString());
      Trace("trigger written");
    }
    catch (Exception ex)
    {
      Trace("trigger failed: " + ex.Message);
      snipRunning = false;
      ShowAgain();
      return;
    }
    snipTicks = 0;
    snipTimer.Start();
  }

  void OnSnipTick(object sender, EventArgs e)
  {
    if (!snipRunning) { snipTimer.Stop(); return; }
    bool done = false;
    try { done = File.Exists(donePath); }
    catch { done = false; }
    snipTicks++;
    if (!done)
    {
      bool claimed = false;
      try { claimed = !File.Exists(triggerPath); }
      catch { claimed = false; }
      if (!claimed && snipTicks * RESULT_CHECK_MS >= SNIP_CLAIM_MS)
      {
        // Nobody picked the request up (client gone): withdraw it and recover.
        Trace("trigger unclaimed; recover");
        try { if (File.Exists(triggerPath)) File.Delete(triggerPath); } catch { }
        done = true;
      }
      else if (claimed && snipTicks * RESULT_CHECK_MS > SNIP_SAFETY_MS)
      {
        // Host never answered: recover so the widget cannot stay hidden forever.
        Trace("snip safety timeout");
        done = true;
      }
    }
    if (!done) return;

    snipTimer.Stop();
    try { if (File.Exists(donePath)) File.Delete(donePath); } catch { }
    snipRunning = false;
    insideTicks = 0;
    outsideTicks = 0;
    Trace("snip done");
    if (File.Exists(stopPath) || (dshPid > 0 && !ProcessExists(dshPid)))
    {
      CloseWidget();
      return;
    }
    ShowAgain();
  }

  void ShowAgain()
  {
    if (closing) return;
    Visible = true;
    Render();
    RaiseTopMost();
  }

  void CloseWidget()
  {
    if (closing) return;
    closing = true;
    try { hoverTimer.Stop(); } catch { }
    try { snipTimer.Stop(); } catch { }
    try { Capture = false; } catch { }
    try { Visible = false; } catch { }
    try { Close(); } catch { }
  }

  protected override void Dispose(bool disposing)
  {
    if (disposing)
    {
      try { hoverTimer.Dispose(); } catch { }
      try { snipTimer.Dispose(); } catch { }
      try { fontCaption.Dispose(); } catch { }
      try { fontStop.Dispose(); } catch { }
    }
    base.Dispose(disposing);
  }
}
'@
}

[DshShotCamWidget]::EnableDpi()
$form = New-Object DshShotCamWidget($ModeDir, $ParentPid, $X, $Y, $Log)
[System.Windows.Forms.Application]::Run($form)
