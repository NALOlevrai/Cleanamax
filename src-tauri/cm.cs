// Fast, access-denied-proof folder helpers for catalog scripts. Compiled on demand by Use-Cm (see prelude.ps1).
// Never follows junctions/symlinks. Unreadable folders are skipped, not fatal.
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;

public static class Cm {
    static readonly HashSet<string> Skip = new HashSet<string>(StringComparer.OrdinalIgnoreCase) {
        ".git", "node_modules", "Windows", "Program Files", "Program Files (x86)", "ProgramData",
        "$Recycle.Bin", "System Volume Information", "AppData" };
    static readonly string[] VideoExt = { ".mp4", ".mkv", ".mov", ".avi" };

    static bool Link(DirectoryInfo d) { return (d.Attributes & FileAttributes.ReparsePoint) != 0; }
    static bool Is(string a, string b) { return string.Equals(a, b, StringComparison.OrdinalIgnoreCase); }

    // {bytes, files} of everything under dir.
    public static long[] Size(string dir) { var t = new long[2]; Sum(new DirectoryInfo(dir), t); return t; }
    static void Sum(DirectoryInfo d, long[] t) {
        try { foreach (var f in d.EnumerateFiles()) { t[0] += f.Length; t[1]++; } } catch { }
        try { foreach (var s in d.EnumerateDirectories()) if (!Link(s)) Sum(s, t); } catch { }
    }

    // One rule for a temp folder, {bytes, files, failed}: a top-level file goes if not written since cutoff; a top-level
    // folder is a unit, kept whole if anything inside it (any depth) was written since cutoff, removed whole otherwise.
    // With del it deletes (a locked file counts in `failed`, paths listed, max 50). Top-level folders named in skip are kept.
    // Same walk for detect and apply, so the sizes match.
    public static long[] Old(string dir, DateTime cutoff, string[] skip, bool del, List<string> failed) {
        var t = new long[3];
        var keep = new HashSet<string>(skip, StringComparer.OrdinalIgnoreCase);
        var root = new DirectoryInfo(dir);
        try {
            foreach (var f in root.EnumerateFiles()) if (f.LastWriteTime < cutoff) Take(f, del, failed, t);
        } catch { }
        try {
            foreach (var s in root.EnumerateDirectories()) {
                if (Link(s) || keep.Contains(s.Name) || Recent(s, cutoff)) continue;
                TakeDir(s, del, failed, t);
                if (del) { try { s.Delete(false); } catch { } }
            }
        } catch { }
        return t;
    }
    // True as soon as the folder or anything under it was written since cutoff. Unreadable counts as recent: not provably idle.
    public static bool Recent(DirectoryInfo d, DateTime cutoff) {
        try {
            if (d.LastWriteTime >= cutoff) return true;
            foreach (var f in d.EnumerateFiles()) if (f.LastWriteTime >= cutoff) return true;
            foreach (var s in d.EnumerateDirectories()) if (!Link(s) && Recent(s, cutoff)) return true;
        } catch { return true; }
        return false;
    }
    public static bool Recent(string dir, DateTime cutoff) { return Recent(new DirectoryInfo(dir), cutoff); }
    static void Take(FileInfo f, bool del, List<string> failed, long[] t) {
        try {
            long len = f.Length;
            if (del) { f.Attributes = FileAttributes.Normal; f.Delete(); }
            t[0] += len; t[1]++;
        } catch { t[2]++; if (failed.Count < 50) failed.Add(f.FullName); }
    }
    static void TakeDir(DirectoryInfo d, bool del, List<string> failed, long[] t) {
        try { foreach (var f in d.EnumerateFiles()) Take(f, del, failed, t); } catch { }
        try {
            foreach (var s in d.EnumerateDirectories()) {
                if (Link(s)) continue;
                TakeDir(s, del, failed, t);
                if (del) { try { s.Delete(false); } catch { } }
            }
        } catch { }
    }

    // Size of the folders directly under each root, plus those up to 2 levels under `deep` (the user profile).
    // One pass per root, roots in parallel. A root that contains `deep` lists the folders under it, not itself.
    public static Dictionary<string, long> Tree(string[] roots, string deep) {
        var o = new ConcurrentDictionary<string, long>();
        Parallel.ForEach(roots, r => Walk(r, 0, deep, o));
        return new Dictionary<string, long>(o);
    }
    static int Depth(string p) { int n = 0; foreach (var c in p) if (c == '\\') n++; return n; }
    static long Walk(string path, int lvl, string deep, ConcurrentDictionary<string, long> o) {
        long total = 0; var d = new DirectoryInfo(path);
        try { foreach (var f in d.EnumerateFiles()) total += f.Length; } catch { }
        var subs = new List<string>();
        try { foreach (var s in d.EnumerateDirectories()) if (!Link(s)) subs.Add(s.FullName); } catch { }
        if (lvl <= 5) Parallel.ForEach(subs, s => Interlocked.Add(ref total, Walk(s, lvl + 1, deep, o)));
        else foreach (var s in subs) total += Walk(s, lvl + 1, deep, o);
        bool inProfile = path.StartsWith(deep + "\\", StringComparison.OrdinalIgnoreCase) && Depth(path) - Depth(deep) <= 2;
        bool top = lvl == 1 && !deep.StartsWith(path + "\\", StringComparison.OrdinalIgnoreCase);
        if (top || inProfile) o[path] = total;
        return total;
    }

    // "kind|dir" for every project marker found up to maxDepth levels under root.
    public static List<string> Projects(string root, int maxDepth) {
        var o = new List<string>(); Find(new DirectoryInfo(root), 0, maxDepth, o); return o;
    }
    static void Find(DirectoryInfo d, int lvl, int max, List<string> o) {
        try {
            foreach (var f in d.EnumerateFiles()) {
                var n = f.Name;
                if (Is(n, "project.godot")) o.Add("godot|" + d.FullName);
                else if (Is(n, "build.gradle") || Is(n, "build.gradle.kts")) o.Add("gradle|" + d.FullName);
                else if (n.EndsWith(".uproject", StringComparison.OrdinalIgnoreCase)) o.Add("unreal|" + d.FullName);
            }
            if (lvl >= max) return;
            foreach (var s in d.EnumerateDirectories()) {
                var n = s.Name;
                if (Link(s) || Skip.Contains(n) || Is(n, ".godot") || Is(n, "build") || Is(n, ".gradle")
                    || Is(n, "Intermediate") || Is(n, "Saved") || Is(n, "DerivedDataCache")) continue;
                Find(s, lvl + 1, max, o);
            }
        } catch { }
    }

    // "bytes|path" for every video file of at least min bytes under root.
    public static List<string> Videos(string root, long min) {
        var o = new List<string>(); Vid(new DirectoryInfo(root), min, o); return o;
    }
    static void Vid(DirectoryInfo d, long min, List<string> o) {
        try {
            foreach (var f in d.EnumerateFiles()) {
                if (f.Length < min) continue;
                foreach (var e in VideoExt) if (Is(f.Extension, e)) { o.Add(f.Length + "|" + f.FullName); break; }
            }
        } catch { }
        try { foreach (var s in d.EnumerateDirectories()) if (!Link(s) && !Skip.Contains(s.Name)) Vid(s, min, o); } catch { }
    }

    // Move a file or folder to the Recycle Bin. No NOCONFIRMATION flag on purpose: if Windows would
    // delete it for good (too big for the bin) it asks first. Returns 0 on success.
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FileOp {
        public IntPtr hwnd; public uint func; public string from; public string to;
        public ushort flags; public bool aborted; public IntPtr mappings; public string title;
    }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SHFileOperation(ref FileOp op);
    public static int Trash(string path) {
        var op = new FileOp { func = 3, from = path + "\0", flags = 0x40 | 0x400 | 0x4 }; // DELETE, ALLOWUNDO|NOERRORUI|SILENT
        int r = SHFileOperation(ref op);
        return r != 0 ? r : (op.aborted ? 1 : 0);
    }
}

// Hardware queries for the performance module (C# 5 syntax: Add-Type in Windows PowerShell).
public static class Hw {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public ushort dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public uint dmFields;
        public int dmPositionX, dmPositionY;
        public uint dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public ushort dmLogPixels;
        public uint dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency, dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DISPLAY_DEVICE {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string dev, uint i, ref DISPLAY_DEVICE dd, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplaySettings(string dev, int mode, ref DEVMODE dm);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string dev, ref DEVMODE dm, IntPtr hwnd, uint flags, IntPtr lp);
    [DllImport("ntdll.dll")] static extern int NtQueryTimerResolution(out uint coarsest, out uint finest, out uint current);

    static DEVMODE NewMode() { var m = new DEVMODE(); m.dmSize = (ushort)Marshal.SizeOf(typeof(DEVMODE)); return m; }

    // "device|current Hz|max Hz at the current resolution" for every display attached to the desktop.
    public static string[] Displays() {
        var o = new List<string>();
        var dd = new DISPLAY_DEVICE(); dd.cb = Marshal.SizeOf(typeof(DISPLAY_DEVICE));
        for (uint i = 0; EnumDisplayDevices(null, i, ref dd, 0); i++) {
            if ((dd.StateFlags & 1) == 0) continue; // DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
            var cur = NewMode();
            if (!EnumDisplaySettings(dd.DeviceName, -1, ref cur)) continue;
            uint max = cur.dmDisplayFrequency;
            var m = NewMode();
            for (int k = 0; EnumDisplaySettings(dd.DeviceName, k, ref m); k++)
                if (m.dmPelsWidth == cur.dmPelsWidth && m.dmPelsHeight == cur.dmPelsHeight && m.dmBitsPerPel == cur.dmBitsPerPel
                    && m.dmDisplayOrientation == cur.dmDisplayOrientation && m.dmDisplayFrequency > max) max = m.dmDisplayFrequency;
            o.Add(dd.DeviceName + "|" + cur.dmDisplayFrequency + "|" + max);
        }
        return o.ToArray();
    }

    // Change only the refresh rate of one display (kept after reboot). Tests the mode first. 0 = done, else a DISP_CHANGE_* code.
    public static int SetRate(string dev, uint hz) {
        var m = NewMode();
        if (!EnumDisplaySettings(dev, -1, ref m)) return -100;
        m.dmDisplayFrequency = hz;
        int r = ChangeDisplaySettingsEx(dev, ref m, IntPtr.Zero, 2, IntPtr.Zero); // CDS_TEST
        return r != 0 ? r : ChangeDisplaySettingsEx(dev, ref m, IntPtr.Zero, 1, IntPtr.Zero); // CDS_UPDATEREGISTRY
    }

    // System timer resolution in 100 ns units: {coarsest, finest, current}.
    public static uint[] Timer() { uint a, b, c; NtQueryTimerResolution(out a, out b, out c); return new uint[] { a, b, c }; }
}
