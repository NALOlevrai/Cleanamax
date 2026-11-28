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
    // Same walk for detect and apply, so the sizes match. log(how, path, note), only when deleting: one call per top-level file,
    // two per top-level folder ("deleting" before, so a killed script still names it, then the result).
    public static long[] Old(string dir, DateTime cutoff, string[] skip, bool del, List<string> failed, Action<string, string, string> log = null) {
        if (!del) log = null;
        var t = new long[3];
        var keep = new HashSet<string>(skip, StringComparer.OrdinalIgnoreCase);
        var root = new DirectoryInfo(dir);
        try {
            foreach (var f in root.EnumerateFiles()) if (f.LastWriteTime < cutoff) {
                bool ok = Take(f, del, failed, t);
                if (log != null) log(ok ? "deleted" : "failed", f.FullName, ok ? "" : "in use");
            }
        } catch { }
        try {
            foreach (var s in root.EnumerateDirectories()) {
                if (Link(s) || keep.Contains(s.Name) || Recent(s, cutoff)) continue;
                if (log != null) log("deleting", s.FullName, "folder");
                long n = t[1], k = t[2];
                TakeDir(s, del, failed, t);
                if (del) { try { s.Delete(false); } catch { } }
                if (log != null) { s.Refresh(); log(s.Exists ? "partly deleted" : "deleted", s.FullName, "folder: " + (t[1] - n) + " file(s) deleted, " + (t[2] - k) + " in use"); }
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
    static bool Take(FileInfo f, bool del, List<string> failed, long[] t) {
        try {
            long len = f.Length;
            if (del) { f.Attributes = FileAttributes.Normal; f.Delete(); }
            t[0] += len; t[1]++; return true;
        } catch { t[2]++; if (failed.Count < 50) failed.Add(f.FullName); return false; }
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

    // "bytes|ticks|path" for every file of at least min bytes under root (ticks = last write, UTC). exts = allowed extensions (null = any).
    // Folders named in skip (plus the built-in Skip list) are not entered; "OneDrive*" in skip also skips every folder starting with OneDrive, ".*" every folder starting with a dot.
    public static List<string> Files(string root, long min, string[] exts, string[] skip) {
        var o = new List<string>();
        Fil(new DirectoryInfo(root), min, exts, SkipSet(skip), o);
        return o;
    }
    static HashSet<string> SkipSet(string[] extra) {
        var sk = new HashSet<string>(Skip, StringComparer.OrdinalIgnoreCase);
        if (extra != null) foreach (var s in extra) sk.Add(s);
        return sk;
    }
    static bool Skipped(HashSet<string> sk, string n) {
        return sk.Contains(n) || (sk.Contains("OneDrive*") && n.StartsWith("OneDrive", StringComparison.OrdinalIgnoreCase)) || (sk.Contains(".*") && n.StartsWith("."));
    }
    static void Fil(DirectoryInfo d, long min, string[] exts, HashSet<string> sk, List<string> o) {
        try {
            foreach (var f in d.EnumerateFiles()) {
                if (f.Length < min) continue;
                bool ok = exts == null;
                if (!ok) foreach (var e in exts) if (Is(f.Extension, e)) { ok = true; break; }
                if (ok) o.Add(f.Length + "|" + f.LastWriteTimeUtc.Ticks + "|" + f.FullName);
            }
        } catch { }
        try { foreach (var s in d.EnumerateDirectories()) if (!Link(s) && !Skipped(sk, s.Name)) Fil(s, min, exts, sk, o); } catch { }
    }

    // SHA-256 (hex) of a whole file, or of its first + last MB when quick is true.
    public static string Hash(string path, bool quick) {
        using (var s = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
        using (var h = System.Security.Cryptography.SHA256.Create()) {
            byte[] r;
            if (!quick) r = h.ComputeHash(s);
            else {
                var b = new byte[1 << 20];
                h.TransformBlock(b, 0, Fill(s, b), null, 0);
                s.Seek(Math.Max(0, s.Length - (1 << 20)), SeekOrigin.Begin);
                h.TransformBlock(b, 0, Fill(s, b), null, 0);
                h.TransformFinalBlock(new byte[0], 0, 0);
                r = h.Hash;
            }
            return BitConverter.ToString(r).Replace("-", "");
        }
    }
    static int Fill(Stream s, byte[] b) { int n = 0, k; while (n < b.Length && (k = s.Read(b, n, b.Length - n)) > 0) n += k; return n; }

    // "hash|bytes|ticks|path" for every file of at least min bytes under the roots that has an identical twin in any of them (same size, same quick hash, same full hash).
    public static List<string> Dups(string[] roots, long min, string[] skip) {
        var bySize = new Dictionary<long, List<string[]>>();
        var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase); // a root inside another must not make a file its own twin
        foreach (var root in roots) foreach (var l in Files(root, min, null, skip)) {
            var f = l.Split(new[] { '|' }, 3);
            if (!seen.Add(f[2])) continue;
            List<string[]> g; long n = long.Parse(f[0]);
            if (!bySize.TryGetValue(n, out g)) bySize[n] = g = new List<string[]>();
            g.Add(f);
        }
        var o = new ConcurrentBag<string>();
        var opt = new ParallelOptions { MaxDegreeOfParallelism = 4 };
        Parallel.ForEach(bySize.Values, opt, g => {
            if (g.Count < 2) return;
            foreach (var q in Group(g, true).Values)
                foreach (var t in Group(q, false))
                    foreach (var f in t.Value) o.Add(t.Key + "|" + f[0] + "|" + f[1] + "|" + f[2]);
        });
        return new List<string>(o);
    }
    // Files of g that share a hash with at least one other file of g (unreadable files drop out).
    static Dictionary<string, List<string[]>> Group(List<string[]> g, bool quick) {
        var m = new Dictionary<string, List<string[]>>();
        foreach (var f in g) {
            string h; try { h = Hash(f[2], quick); } catch { continue; }
            List<string[]> q; if (!m.TryGetValue(h, out q)) m[h] = q = new List<string[]>();
            q.Add(f);
        }
        var o = new Dictionary<string, List<string[]>>();
        foreach (var kv in m) if (kv.Value.Count > 1) o[kv.Key] = kv.Value;
        return o;
    }

    // Folders with no file anywhere inside (only empty subfolders), outermost only, up to maxDepth levels under root.
    // The folders directly under root are never listed. Hidden/system folders, links, skipped and unreadable folders count as "not empty".
    public static List<string> Empty(string root, int maxDepth, string[] skip) {
        var o = new List<string>();
        Emp(new DirectoryInfo(root), 0, maxDepth, SkipSet(skip), o);
        return o;
    }
    // True if d holds nothing but empty folders. When it does not, its empty children are listed (not for the root: its children stay).
    static bool Emp(DirectoryInfo d, int lvl, int max, HashSet<string> sk, List<string> o) {
        var empty = new List<string>(); bool all = true;
        try {
            foreach (var f in d.EnumerateFiles()) { all = false; break; }
            foreach (var s in d.EnumerateDirectories()) {
                bool hidden = (s.Attributes & (FileAttributes.Hidden | FileAttributes.System)) != 0;
                // dot-folders (.claude, .cargo, .sdk...) belong to tools: never touched
                if (Link(s) || hidden || Skipped(sk, s.Name) || lvl >= max || s.Name.StartsWith(".")) { all = false; continue; }
                if (Emp(s, lvl + 1, max, sk, o)) empty.Add(s.FullName); else all = false;
            }
        } catch { return false; }
        if (!all && lvl >= 1) o.AddRange(empty);
        return all;
    }

    // Move a file or folder to the Recycle Bin. Never shows UI (the script runs in a hidden process, nobody could answer): NOCONFIRMATION + NOERRORUI + SILENT.
    // NOCONFIRMATION would let Windows delete for good what is too big for the bin, so Remove-ToBin checks Test-BinFits first. Returns 0 on success.
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct FileOp {
        public IntPtr hwnd; public uint func; public string from; public string to;
        public ushort flags; public bool aborted; public IntPtr mappings; public string title;
    }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SHFileOperation(ref FileOp op);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool GetVolumeNameForVolumeMountPoint(string mp, System.Text.StringBuilder name, uint len);
    // "{guid}" of the volume mounted at root ("C:\"), "" if unknown. Names the drive in the Recycle Bin settings.
    public static string VolumeGuid(string root) {
        var sb = new System.Text.StringBuilder(64);
        string v = GetVolumeNameForVolumeMountPoint(root, sb, 64) ? sb.ToString() : "";
        int a = v.IndexOf('{'), b = v.IndexOf('}');
        return a >= 0 && b > a ? v.Substring(a, b - a + 1) : "";
    }
    public static int Trash(string path) {
        var op = new FileOp { func = 3, from = path + "\0", flags = 0x40 | 0x400 | 0x4 | 0x10 }; // DELETE, ALLOWUNDO|NOERRORUI|SILENT|NOCONFIRMATION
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
