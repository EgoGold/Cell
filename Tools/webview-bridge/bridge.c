/*
 * Cell's web view bridge, also the layer's window helper: games whose window is as big as the screen are fitted to
 * it without a title bar (fit_to_screen).
 *
 * Microsoft Edge WebView2 (the web view inside Tauri apps, the new Epic Games Launcher and many other newer
 * programs) puts the page in a window that belongs to its own process (msedgewebview2.exe), placed inside the
 * app's window. On Windows any process may own a window inside another's. Wine's Mac driver can't show that:
 * each Mac window belongs to one process, so the page is drawn nowhere and the app shows an empty panel.
 *
 * This small program runs beside the Windows programs of a layer. Every quarter second it looks for a
 * Chromium window ("Chrome_WidgetWin_1") whose parent belongs to another process, lifts it out into a window
 * of its own (which the Mac driver can show) owned by the app's window, and from then on keeps it exactly
 * over the place it belongs: it follows the app's window when that moves or changes size, hides with it, and
 * comes to the front with it. Mouse and keyboard go to the page as before. It quits when no other program is
 * left in the layer. One copy per layer (a named mutex). No C runtime: kernel32 only, a few kilobytes.
 *
 * Build: python3 -I Tools/webview-bridge/build.py   (needs only Xcode's clang)
 */
typedef __WCHAR_TYPE__ wchar;
typedef int BOOL; typedef unsigned long DWORD; typedef void *HANDLE; typedef long long LPARAM;
typedef struct { long left, top, right, bottom; } RECT; typedef struct { long x, y; } POINT;
typedef struct { DWORD dwSize, cntUsage, th32ProcessID; unsigned long long th32DefaultHeapID; DWORD th32ModuleID, cntThreads,
                 th32ParentProcessID; long pcPriClassBase; DWORD dwFlags; wchar szExeFile[260]; } PROCESSENTRY32W;
__declspec(dllimport) void ExitProcess(unsigned code);
__declspec(dllimport) HANDLE LoadLibraryW(const wchar *name);
__declspec(dllimport) void *GetProcAddress(HANDLE module, const char *name);
__declspec(dllimport) void Sleep(DWORD ms);
__declspec(dllimport) HANDLE CreateMutexW(void *attributes, BOOL owner, const wchar *name);
__declspec(dllimport) DWORD GetLastError(void);
__declspec(dllimport) DWORD GetCurrentProcessId(void);
__declspec(dllimport) HANDLE CreateToolhelp32Snapshot(DWORD flags, DWORD pid);
__declspec(dllimport) BOOL Process32FirstW(HANDLE snapshot, PROCESSENTRY32W *entry);
__declspec(dllimport) BOOL Process32NextW(HANDLE snapshot, PROCESSENTRY32W *entry);
__declspec(dllimport) BOOL CloseHandle(HANDLE handle);
__declspec(dllimport) unsigned long long GetTickCount64(void);
int _fltused = 0;

static BOOL (*EnumWindows)(BOOL (*)(HANDLE, LPARAM), LPARAM);
static BOOL (*EnumChildWindows)(HANDLE, BOOL (*)(HANDLE, LPARAM), LPARAM);
static DWORD (*GetWindowThreadProcessId)(HANDLE, DWORD *);
static int (*GetClassNameW)(HANDLE, wchar *, int);
static HANDLE (*SetParent)(HANDLE, HANDLE);
static HANDLE (*GetParent)(HANDLE);
static HANDLE (*GetAncestor)(HANDLE, unsigned);
static HANDLE (*GetForegroundWindow)(void);
static BOOL (*SetForegroundWindow)(HANDLE);
static long long (*GetWindowLongPtrW)(HANDLE, int);
static long long (*SetWindowLongPtrW)(HANDLE, int, long long);
static BOOL (*SetWindowPos)(HANDLE, HANDLE, int, int, int, int, unsigned);
static BOOL (*GetClientRect)(HANDLE, RECT *);
static BOOL (*GetWindowRect)(HANDLE, RECT *);
static BOOL (*ClientToScreen)(HANDLE, POINT *);
static BOOL (*IsWindow)(HANDLE);
static BOOL (*IsWindowVisible)(HANDLE);
static BOOL (*IsIconic)(HANDLE);
static BOOL (*ShowWindow)(HANDLE, int);
static int (*GetSystemMetrics)(int);
static BOOL (*GetLayeredWindowAttributes)(HANDLE, DWORD *, unsigned char *, DWORD *);
static int (*GetWindowTextW)(HANDLE, wchar *, int);
static BOOL (*SetProcessDPIAware)(void);
static unsigned (*GetDpiForSystem)(void);
static HANDLE (*GetDlgItem)(HANDLE, int);
static BOOL (*PostMessageW)(HANDLE, unsigned, unsigned long long, LPARAM);
static long long (*SendMessageTimeoutW)(HANDLE, unsigned, unsigned long long, LPARAM, unsigned, unsigned, unsigned long long *);
static long (*RegGetValueW)(HANDLE, const wchar *, const wchar *, DWORD, DWORD *, void *, DWORD *);

#define GWL_STYLE (-16)
#define GWLP_HWNDPARENT (-8)
#define WS_CHILD 0x40000000LL
#define WS_POPUP 0x80000000LL
#define SWP_NOSIZE 0x1
#define SWP_NOMOVE 0x2
#define SWP_NOZORDER 0x4
#define SWP_NOACTIVATE 0x10
#define SWP_FRAMECHANGED 0x20
#define SWP_SHOWWINDOW 0x40
#define GA_ROOT 2

#define CAPACITY 32
static struct { HANDLE view, host, top; BOOL hidden, xbox; } views[CAPACITY];
static int count;

static int same(const wchar *a, const wchar *b) { while (*a && *a == *b) { a++; b++; } return *a == *b; }
static wchar lower(wchar c) { return c >= 'A' && c <= 'Z' ? c + 32 : c; }
static int same_name(const wchar *a, const wchar *b) { while (*a && lower(*a) == lower(*b)) { a++; b++; } return lower(*a) == lower(*b); }

static BOOL is_xbox_dialog(HANDLE hwnd) {
    wchar name[64];
    return GetClassNameW(hwnd, name, 64) && same(name, L"WoodstockWebView2VisibleWindowClass");
}

/* Where the view belongs on screen: its old parent's client area. */
static BOOL place(int i, RECT *area) {
    POINT origin = {0, 0};
    if (!ClientToScreen(views[i].host, &origin) || !GetClientRect(views[i].host, area)) return 0;
    area->left = origin.x; area->top = origin.y;
    return area->right > 0 && area->bottom > 0;
}

/* Under Retina / 192 DPI, FH5 creates its Xbox sign-in dialog at ~235x338 (half the normal
   Microsoft login card width), clipping buttons behind scrollbars. Give it room to show the
   full sign-in flow and keep its WebView2 host child synced to the dialog's client area. */
static void fit_xbox_dialog(int i) {
    unsigned dpi = GetDpiForSystem ? GetDpiForSystem() : 96;
    if (dpi < 96) dpi = 96;
    int min_w = (int)(460u * dpi / 96u), min_h = (int)(620u * dpi / 96u);
    int target_w = (int)(500u * dpi / 96u), target_h = (int)(680u * dpi / 96u);
    int pad_x = (int)(20u * dpi / 96u), pad_top = (int)(40u * dpi / 96u), pad_bottom = (int)(20u * dpi / 96u);
    RECT wr = {0, 0, 0, 0}, client = {0, 0, 0, 0}, host = {0, 0, 0, 0};
    if (GetWindowRect(views[i].top, &wr)) {
        int cur_w = (int)(wr.right - wr.left), cur_h = (int)(wr.bottom - wr.top);
        if (cur_w > 0 && cur_h > 0 && (cur_w < min_w || cur_h < min_h)) {
            int sw = GetSystemMetrics(0), sh = GetSystemMetrics(1);
            int w = cur_w < target_w ? target_w : cur_w;
            int h = cur_h < target_h ? target_h : cur_h;
            if (sw > pad_x * 4 && w > sw - pad_x * 2) w = sw - pad_x * 2;
            if (sh > (pad_top + pad_bottom) * 2 && h > sh - pad_top - pad_bottom) h = sh - pad_top - pad_bottom;
            int x = (int)(wr.left + (cur_w - w) / 2);
            int y = (int)(wr.top + (cur_h - h) / 2);
            if (sw > w) {
                if (x < pad_x) x = pad_x;
                if (x + w > sw - pad_x) x = sw - w - pad_x;
            }
            if (sh > h) {
                if (y < pad_top) y = pad_top;
                if (y + h > sh - pad_bottom) y = sh - h - pad_bottom;
            }
            SetWindowPos(views[i].top, 0, x, y, w, h, SWP_NOZORDER | SWP_NOACTIVATE);
        }
    }
    if (GetClientRect(views[i].top, &client) && client.right > 0 && client.bottom > 0) {
        if (!GetClientRect(views[i].host, &host) || host.right != client.right || host.bottom != client.bottom) {
            SetWindowPos(views[i].host, 0, 0, 0, (int)client.right, (int)client.bottom, SWP_NOZORDER | SWP_NOACTIVATE);
        }
    }
}

static BOOL each_child(HANDLE hwnd, LPARAM unused) {
    wchar name[64]; DWORD pid = 0, parent_pid = 0;
    if (count >= CAPACITY || !GetClassNameW(hwnd, name, 64) || !same(name, L"Chrome_WidgetWin_1")) return 1;
    HANDLE parent = GetParent(hwnd);
    if (!parent) return 1;
    GetWindowThreadProcessId(hwnd, &pid);
    GetWindowThreadProcessId(parent, &parent_pid);
    if (!pid || !parent_pid || pid == parent_pid) return 1;
    int i = count++;
    views[i].view = hwnd; views[i].host = parent; views[i].top = GetAncestor(parent, GA_ROOT); views[i].hidden = 0;
    views[i].xbox = is_xbox_dialog(views[i].top);
    if (views[i].xbox) fit_xbox_dialog(i);
    RECT area = {0, 0, 0, 0};
    BOOL placed = place(i, &area);
    long long style = GetWindowLongPtrW(hwnd, GWL_STYLE);
    SetParent(hwnd, 0);
    SetWindowLongPtrW(hwnd, GWL_STYLE, (style & ~WS_CHILD) | WS_POPUP);
    // A popup owned by the Xbox dialog has a second owner above it (the full-screen
    // game). Wine's Mac driver can drop the browser's entire native surface in that chain.
    SetWindowLongPtrW(hwnd, GWLP_HWNDPARENT, views[i].xbox ? 0 : (long long)views[i].top);
    if (placed) SetWindowPos(hwnd, 0, area.left, area.top, area.right, area.bottom, SWP_FRAMECHANGED | SWP_SHOWWINDOW | SWP_NOACTIVATE
                             | (views[i].xbox ? 0 : SWP_NOZORDER));
    return 1;
}

#define WS_CAPTION 0x00C00000LL
#define WS_THICKFRAME 0x00040000LL
#define WS_SYSMENU 0x00080000LL
#define WS_MINIMIZEBOX 0x00020000LL
#define WS_MAXIMIZEBOX 0x00010000LL

static const wchar *helpers[];
static DWORD helper_pids[64]; static int helper_count;
static DWORD fh5_pid;
static HANDLE handled_driver_warning;

static BOOL read_driver_warning(HANDLE control, LPARAM found_address) {
    wchar type[16], message[1024];
    if (!GetClassNameW(control, type, 16) || !same_name(type, L"Static")) return 1;
    unsigned long long length = 0;
    int *status = (int *)found_address;
    if (!SendMessageTimeoutW(control, 0x000D, 1024, (LPARAM)message, 2, 100, &length) || length >= 1023) return 1;
    for (unsigned long long i = 0; i + 4 < length; i++) {
        const wchar *code = message + i;
        if (code[0] != 'F' || code[1] != 'H' || code[2] < '0' || code[2] > '9') continue;
        if (code[2] != '3' || code[3] != '0' || code[4] != '2' || (i + 5 < length && code[5] >= '0' && code[5] <= '9')) {
            *status = -1;
            return 0;
        }
        *status = 1;
    }
    return 1;
}

static void ignore_driver_warning(HANDLE hwnd) {
    if (!fh5_pid || hwnd == handled_driver_warning || !IsWindowVisible(hwnd)) return;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    wchar type[16];
    if (pid != fh5_pid || !GetClassNameW(hwnd, type, 16) || !same(type, L"#32770")) return;
    HANDLE ignore = GetDlgItem(hwnd, 2);  /* FH5's Ignore Warning button */
    if (!ignore || !GetDlgItem(hwnd, 1) || !GetDlgItem(hwnd, 3)) return;
    int status = 0;
    EnumChildWindows(hwnd, read_driver_warning, (LPARAM)&status);
    if (status < 0) return;
    // The game can draw a blank warning body on Wine. In that case confirm the exact
    // dialog caption and its Ignore button before sending the button command.
    if (status == 0) {
        wchar caption[80], button[64];
        unsigned long long length = 0;
        if (!GetWindowTextW(hwnd, caption, 80) || !same_name(caption, L"Forza Horizon 5 Compatibility Warning")
            || !SendMessageTimeoutW(ignore, 0x000D, 64, (LPARAM)button, 2, 100, &length)
            || (length && !same_name(button, L"Ignore Warning"))) return;
    }
    if (PostMessageW(hwnd, 0x0111, 2, (LPARAM)ignore)) handled_driver_warning = hwnd;
}

#define WS_EX_LAYERED 0x80000LL
#define WS_EX_TRANSPARENT 0x20LL

/* A game's window whose picture is as big as the screen is meant to fill it. On Windows its title bar may hang over
   the top edge; on a Mac the window was pushed under the menu bar and partly off the screen, and clicks missed (Draw &
   Guess, a windowed game sized to the whole screen). Like "borderless" tools on Windows: no title bar or frame, placed
   exactly over the screen. */
static void fit_to_screen(HANDLE hwnd) {
    if (!IsWindowVisible(hwnd) || IsIconic(hwnd) || GetParent(hwnd)) return;
    long long style = GetWindowLongPtrW(hwnd, GWL_STYLE);
    if ((style & WS_CHILD) || (style & WS_CAPTION) != WS_CAPTION) return;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    for (int i = 0; i < helper_count; i++) if (helper_pids[i] == pid) return;
    RECT client;
    int width = GetSystemMetrics(0), height = GetSystemMetrics(1);
    if (!GetClientRect(hwnd, &client) || width <= 0 || client.right + 2 < width || client.bottom + 2 < height) return;
    SetWindowLongPtrW(hwnd, GWL_STYLE, style & ~(WS_CAPTION | WS_THICKFRAME | WS_SYSMENU | WS_MINIMIZEBOX | WS_MAXIMIZEBOX));
    SetWindowPos(hwnd, 0, 0, 0, width, height, SWP_FRAMECHANGED | SWP_NOZORDER | SWP_NOACTIVATE);
}

/* See-through game windows. A window that is layered but has no layered-window settings lets Windows' desktop
   composition show the game's own transparency (DwmExtendFrameIntoClientArea): desktop-pet and idle games that live
   in a strip of the screen (Maltese's Fluffy Onsen). Wine's Mac driver can't, and showed black instead. Their titles
   (and whether clicks should pass through, WS_EX_TRANSPARENT) go to C:\windows\temp\cell-overlays.txt; Cell's Mac
   helper in the game makes those windows see-through. */
static char overlays[4096], written[4096];
static int overlay_length;
static char webviews[4096], webviews_written[4096];
__declspec(dllimport) HANDLE CreateFileW(const wchar *, DWORD, DWORD, void *, DWORD, DWORD, HANDLE);
__declspec(dllimport) BOOL WriteFile(HANDLE, const void *, DWORD, DWORD *, void *);
__declspec(dllimport) int WideCharToMultiByte(unsigned, DWORD, const wchar *, int, char *, int, const char *, BOOL *);

static void write_temp_file(const wchar *path, const char *data, int length, char *previous, int capacity) {
    int same_text = 1;
    for (int i = 0; i <= length && i < capacity; i++) if (data[i] != previous[i]) { same_text = 0; break; }
    if (same_text) return;
    for (int i = 0; i <= length && i < capacity; i++) previous[i] = data[i];
    HANDLE file = CreateFileW(path, 0x40000000, 3, 0, 2, 0, 0);
    if (file == (HANDLE)-1) return;
    DWORD done = 0;
    WriteFile(file, data, length, &done, 0);
    CloseHandle(file);
}

static void note_overlay(HANDLE hwnd) {
    if (!IsWindowVisible(hwnd) || GetParent(hwnd)) return;
    long long ex = GetWindowLongPtrW(hwnd, -20);
    if (!(ex & WS_EX_LAYERED)) return;
    DWORD key = 0, flags = 0; unsigned char alpha = 0;
    if (GetLayeredWindowAttributes && GetLayeredWindowAttributes(hwnd, &key, &alpha, &flags)
        && !(flags & 1) && !(ex & WS_EX_TRANSPARENT)) return;   /* classic alpha-only layered window */
    wchar title[128];
    int n = GetWindowTextW(hwnd, title, 128);
    if (n <= 0) return;
    int room = (int)sizeof(overlays) - overlay_length - 8;
    if (room <= 0) return;
    int bytes = WideCharToMultiByte(65001, 0, title, n, overlays + overlay_length, room, 0, 0);
    if (bytes <= 0) return;
    overlay_length += bytes;
    overlays[overlay_length++] = '\t';
    overlays[overlay_length++] = (ex & WS_EX_TRANSPARENT) ? '1' : '0';
    overlays[overlay_length++] = '\n';
}

static void write_overlays(void) {
    overlays[overlay_length] = 0;
    write_temp_file(L"C:\\windows\\temp\\cell-overlays.txt", overlays, overlay_length, written, (int)sizeof(written));
}

/* Lists active bridged WebView2 host window titles for Cell's Mac helper (Tools/dock-name), so the lifted
   browser window stays above fullscreen or elevated host dialogs without floating over other Mac apps. */
static void write_webviews(void) {
    int length = 0;
    for (int i = 0; i < count; i++) {
        if (views[i].hidden || !IsWindow(views[i].view) || !IsWindow(views[i].top)) continue;
        wchar title[128];
        int n = GetWindowTextW(views[i].top, title, 128);
        int room = (int)sizeof(webviews) - length - 4;
        if (room <= 0) break;
        int bytes = n > 0 ? WideCharToMultiByte(65001, 0, title, n, webviews + length, room, 0, 0) : 0;
        if (bytes < 0) bytes = 0;
        for (int k = 0; k < bytes; k++) {
            char c = webviews[length + k];
            if (c == '\t' || c == '\r' || c == '\n') webviews[length + k] = ' ';
        }
        length += bytes;
        webviews[length++] = '\n';
    }
    webviews[length] = 0;
    write_temp_file(L"C:\\windows\\temp\\cell-webviews.txt", webviews, length, webviews_written, (int)sizeof(webviews_written));
}

static BOOL each_top(HANDLE hwnd, LPARAM unused) {
    EnumChildWindows(hwnd, each_child, 0);
    // An earlier bridge may already have turned the Xbox view into an owned popup.
    HANDLE owner = GetParent(hwnd);
    if (owner && is_xbox_dialog(owner)) each_child(hwnd, 0);
    fit_to_screen(hwnd);
    note_overlay(hwnd);
    ignore_driver_warning(hwnd);
    return 1;
}

static void follow(void) {
    static HANDLE last_foreground;
    HANDLE foreground = GetForegroundWindow();
    for (int i = 0; i < count; i++) {
        if (!IsWindow(views[i].view) || !IsWindow(views[i].host)) {
            /* The page or its place is gone: forget it (a page left without its app is closed by WebView2 itself). */
            if (views[i].xbox && IsWindow(views[i].view)) ShowWindow(views[i].view, 0);
            views[i] = views[--count]; i--;
            continue;
        }
        if (views[i].xbox && IsWindowVisible(views[i].top) && !IsIconic(views[i].top)) {
            fit_xbox_dialog(i);
        }
        RECT area = {0, 0, 0, 0}, now;
        BOOL shown = IsWindowVisible(views[i].host) && !IsIconic(views[i].top) && place(i, &area);
        if (!shown) {
            if (!views[i].hidden) { ShowWindow(views[i].view, 0); views[i].hidden = 1; }
            continue;
        }
        if (views[i].hidden) { ShowWindow(views[i].view, 8); views[i].hidden = 0; }   /* SW_SHOWNA */
        GetWindowRect(views[i].view, &now);
        if (now.left != area.left || now.top != area.top || now.right - now.left != area.right || now.bottom - now.top != area.bottom)
            SetWindowPos(views[i].view, 0, area.left, area.top, area.right, area.bottom, SWP_NOACTIVATE | SWP_NOZORDER);
        /* The app's window was brought to the front (clicked in the Dock, Cmd-Tab): the page comes with it. When
           the page fills the window it also takes the keyboard, like on Windows. */
        if (foreground == views[i].top) {
            // Raise the Xbox page with its dialog. Giving another Mac app focus here
            // can take the entire game out of its full-screen Space.
            if (views[i].xbox) {
                if (foreground != last_foreground)
                    SetWindowPos(views[i].view, 0, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
                continue;
            }
            RECT whole;
            GetClientRect(views[i].top, &whole);
            BOOL fills = area.right * 10 >= whole.right * 8 && area.bottom * 10 >= whole.bottom * 8;
            if (fills) SetForegroundWindow(views[i].view);
            else SetWindowPos(views[i].view, 0, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);   /* HWND_TOP */
        }
    }
    last_foreground = foreground;
}

static const wchar *helpers[] = { L"steam.exe", L"steamwebhelper.exe", L"steamwebhelper_real.exe", L"wineboot.exe", L"winedevice.exe", L"services.exe", L"plugplay.exe", L"explorer.exe", L"rpcss.exe",
                                  L"svchost.exe", L"conhost.exe", L"start.exe", L"tabtip.exe", L"cell-webview-bridge.exe", 0 };

/* Whether anything but Wine's own helpers (and this program) still runs. */
static BOOL programs_running(void) {
    HANDLE snapshot = CreateToolhelp32Snapshot(2, 0);
    if (snapshot == (HANDLE)-1) return 1;
    static PROCESSENTRY32W entry;
    entry.dwSize = sizeof(entry);
    BOOL found = 0;
    DWORD self = GetCurrentProcessId();
    helper_count = 0;
    DWORD previous_fh5_pid = fh5_pid;
    fh5_pid = 0;
    for (BOOL more = Process32FirstW(snapshot, &entry); more; more = Process32NextW(snapshot, &entry)) {
        if (entry.th32ProcessID == self) continue;
        int helper = 0;
        for (int i = 0; helpers[i]; i++) if (same_name(entry.szExeFile, helpers[i])) helper = 1;
        if (helper && helper_count < 64) helper_pids[helper_count++] = entry.th32ProcessID;
        if (RegGetValueW && same_name(entry.szExeFile, L"ForzaHorizon5.exe")) {
            DWORD ignore = 0, size = sizeof(ignore);
            HANDLE current_user = (HANDLE)(long long)-2147483647;  /* HKEY_CURRENT_USER */
            if (!RegGetValueW(current_user, L"Software\\Wine\\AppDefaults\\forzahorizon5.exe",
                              L"CellIgnoreFH302", 0x10, 0, &ignore, &size) && ignore == 1) fh5_pid = entry.th32ProcessID;
        }
        /* Steam itself keeps the session busy but is never resized. */
        if (!helper || same_name(entry.szExeFile, L"steam.exe")) found = 1;
    }
    CloseHandle(snapshot);
    if (fh5_pid != previous_fh5_pid) handled_driver_warning = 0;
    return found;
}

void start(void) {
    CreateMutexW(0, 0, L"CellWebViewBridge");
    if (GetLastError() == 183) ExitProcess(0);   /* already running in this layer */
    HANDLE u = LoadLibraryW(L"user32.dll");
#define F(n) n = (void *)GetProcAddress(u, #n)
    F(EnumWindows); F(EnumChildWindows); F(GetWindowThreadProcessId); F(GetClassNameW); F(SetParent); F(GetParent); F(GetAncestor);
    F(GetForegroundWindow); F(SetForegroundWindow); F(GetWindowLongPtrW); F(SetWindowLongPtrW); F(SetWindowPos); F(GetClientRect);
    F(GetWindowRect); F(ClientToScreen); F(IsWindow); F(IsWindowVisible); F(IsIconic); F(ShowWindow);
    F(GetSystemMetrics); F(SetProcessDPIAware); F(GetDpiForSystem); F(GetLayeredWindowAttributes); F(GetWindowTextW);
    F(GetDlgItem); F(PostMessageW); F(SendMessageTimeoutW);
    HANDLE advapi = LoadLibraryW(L"advapi32.dll");
    if (advapi && GetDlgItem && PostMessageW && SendMessageTimeoutW)
        RegGetValueW = (void *)GetProcAddress(advapi, "RegGetValueW");
    if (SetProcessDPIAware) SetProcessDPIAware();   /* real pixels, like the games that fill the screen */
    programs_running();                              /* learns which processes are helpers */
    int idle = 0;
    unsigned long long looked = 0, checked = GetTickCount64();
    for (;;) {
        unsigned long long now = GetTickCount64();
        if (now - looked >= 100) { overlay_length = 0; EnumWindows(each_top, 0); write_overlays(); looked = now; }
        follow();
        write_webviews();
        if (now - checked >= 2000) {
            checked = now;
            idle = programs_running() ? 0 : idle + 1;
            if (idle >= 5) {
                count = 0;
                write_webviews();
                ExitProcess(0);
            }
        }
        Sleep(count ? 16 : 250);
    }
}
