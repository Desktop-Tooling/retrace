/// Headless smoke + GPU windowed (GLFW + Vello) host for Retrace.
module retrace.host;

import dew;
import dui;
import retrace.ui;
import std.stdio : stderr, writeln;

int runHeadlessSmoke() @trusted
{
    RetraceSession s;
    initRetraceSession(s);
    DuiApp app;
    bindRetraceStates(app, s);
    app.init((ref UiBuilder ui) { return buildRetraceRoot(s); });
    app.frame();
    writeln("retrace gui smoke ok");
    return 0;
}

version (RetraceWindowed)
{
    import dew.backend.vello_backend : VelloRenderBackend;
    import glfw3.api;
    import std.utf : encode;
    version (Windows)
    {
        import core.sys.windows.windows : GetModuleHandleA, HWND, HINSTANCE, LPCWSTR, LPARAM,
            LoadImageW, SendMessageW, GetSystemMetrics, WM_SETICON, ICON_BIG, ICON_SMALL,
            IMAGE_ICON, SM_CXICON, SM_CYICON, SM_CXSMICON, SM_CYSMICON;
        extern (C) HWND glfwGetWin32Window(GLFWwindow* window);

        /// Sets the title-bar and taskbar icon from the icon embedded in the exe (resource ID 1, see assets/icons/retrace.rc).
        private void applyWindowIcon(HWND hwnd) @trusted nothrow @nogc
        {
            auto inst = cast(HINSTANCE) GetModuleHandleA(null);
            auto res = cast(LPCWSTR) cast(size_t) 1;
            auto big = LoadImageW(inst, res, IMAGE_ICON, GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), 0);
            auto small = LoadImageW(inst, res, IMAGE_ICON, GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0);
            if (big !is null) SendMessageW(hwnd, WM_SETICON, ICON_BIG, cast(LPARAM) big);
            if (small !is null) SendMessageW(hwnd, WM_SETICON, ICON_SMALL, cast(LPARAM) small);
        }
    }

    private struct CbCtx
    {
        double scrollOx, scrollOy;
        bool hasScroll;
        dchar[64] chars;
        size_t charCount;
    }

    private extern (C) void scrollCb(GLFWwindow* w, double x, double y) nothrow @nogc
    {
        auto c = cast(CbCtx*) glfwGetWindowUserPointer(w);
        if (c is null) return;
        c.scrollOx += x; c.scrollOy += y; c.hasScroll = true;
    }

    private extern (C) void charCb(GLFWwindow* w, uint cp) nothrow @nogc
    {
        auto c = cast(CbCtx*) glfwGetWindowUserPointer(w);
        if (c is null || c.charCount >= c.chars.length) return;
        c.chars[c.charCount++] = cast(dchar) cp;
    }

    int runWindowedApp() @trusted
    {
        if (!glfwInit()) { stderr.writeln("glfwInit failed"); return 1; }
        scope (exit) glfwTerminate();
        glfwWindowHint(GLFW_CLIENT_API, GLFW_NO_API);
        enum int winW = 1100;
        enum int winH = 740;
        auto window = glfwCreateWindow(winW, winH, "Retrace", null, null);
        if (window is null) return 1;
        scope (exit) glfwDestroyWindow(window);

        auto gpu = new VelloRenderBackend();
        version (Windows)
            applyWindowIcon(glfwGetWin32Window(window));
        version (Windows)
            gpu.attach(cast(void*) glfwGetWin32Window(window), cast(void*) GetModuleHandleA(null), winW, winH);
        if (!gpu.attached) return 1;
        scope (exit) gpu.shutdown();

        RetraceSession s;
        initRetraceSession(s);
        wireRetraceActions(s);

        DuiApp app;
        bindRetraceStates(app, s);
        s.onToggleTheme = () @trusted {
            s.darkMode = !s.darkMode.value;
            app.theme.setMode(s.darkMode.value ? ThemeMode.dark : ThemeMode.light);
            s.bump();
        };
        app.init((ref UiBuilder ui) { return buildRetraceRoot(s); }, gpu);
        app.theme.reset(ThemeMode.dark);

        CbCtx ctx;
        glfwSetWindowUserPointer(window, &ctx);
        glfwSetScrollCallback(window, &scrollCb);
        glfwSetCharCallback(window, &charCb);

        bool mouseWasDown = false;
        double lastMx = -1, lastMy = -1;
        while (!glfwWindowShouldClose(window))
        {
            glfwWaitEventsTimeout(0.05);
            int fw, fh;
            glfwGetFramebufferSize(window, &fw, &fh);
            if (fw <= 0 || fh <= 0) continue;
            float sx = 1f, sy = 1f;
            glfwGetWindowContentScale(window, &sx, &sy);
            app.dew.syncFromFramebuffer(fw, fh, ScaleFactor(sx, sy));
            double mx = 0, my = 0;
            glfwGetCursorPos(window, &mx, &my);
            if (ctx.hasScroll)
            {
                WheelEvent wev;
                wev.x = cast(float) mx; wev.y = cast(float) my;
                wev.dx = cast(float)(ctx.scrollOx * 48.0);
                wev.dy = cast(float)(-ctx.scrollOy * 108.0);
                ctx.scrollOx = 0; ctx.scrollOy = 0; ctx.hasScroll = false;
                app.wheel(wev);
            }
            if (ctx.charCount > 0)
            {
                foreach (ci; 0 .. ctx.charCount)
                {
                    char[4] cbuf;
                    const n = encode(cbuf, ctx.chars[ci]);
                    TextInputEvent tev;
                    tev.text = cbuf[0 .. n].idup;
                    app.textInput(tev);
                }
                ctx.charCount = 0;
            }
            const down = glfwGetMouseButton(window, GLFW_MOUSE_BUTTON_LEFT) == GLFW_PRESS;
            if (down != mouseWasDown || mx != lastMx || my != lastMy)
            {
                PointerEvent ev;
                ev.x = cast(float) mx; ev.y = cast(float) my;
                ev.kind = PointerKind.Mouse;
                ev.phase = (down != mouseWasDown)
                    ? (down ? PointerPhase.Down : PointerPhase.Up)
                    : PointerPhase.Move;
                ev.button = PointerButton.Left;
                ev.pressed = down;
                ev.primary = true;
                app.pointer(ev);
                if (down != mouseWasDown) app.requestRebuild();
            }
            mouseWasDown = down;
            lastMx = mx;
            lastMy = my;
            tickRetrace(s);
            app.frame();
        }
        return 0;
    }
}
else
{
    int runWindowedApp() @trusted { return runHeadlessSmoke(); }
}
