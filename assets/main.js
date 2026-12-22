/* ZNotes 交互：主题切换、侧边栏抽屉、代码复制（固定右上角）、页内目录高亮与移动端悬浮目录 */
(function () {
    "use strict";

    var root = document.documentElement;
    var colorSchemeMeta = document.querySelector('meta[name="color-scheme"]');

    function applyTheme(theme) {
        root.setAttribute("data-theme", theme);
        if (colorSchemeMeta) {
            colorSchemeMeta.setAttribute("content", theme === "light" ? "only light" : "only dark");
        }
    }

    // 1. 主题：优先 localStorage，其次跟随系统
    var stored = null;
    try {
        stored = localStorage.getItem("znotes-theme");
    } catch (e) {}
    if (stored === "light" || stored === "dark") {
        applyTheme(stored);
    }

    function currentTheme() {
        var attr = root.getAttribute("data-theme");
        if (attr) return attr;
        return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
            ? "dark"
            : "light";
    }

    var themeBtn = document.querySelector("[data-theme-toggle]");
    if (themeBtn) {
        themeBtn.addEventListener("click", function () {
            var next = currentTheme() === "dark" ? "light" : "dark";
            applyTheme(next);
            try {
                localStorage.setItem("znotes-theme", next);
            } catch (e) {}
        });
    }

    // 2. 侧边栏抽屉（移动端）
    var sidebar = document.querySelector("[data-sidebar]");
    var backdrop = document.querySelector("[data-backdrop]");
    var menuBtn = document.querySelector("[data-menu]");

    function closeSidebar() {
        if (sidebar) sidebar.classList.remove("open");
        if (backdrop) backdrop.classList.remove("show");
    }

    if (menuBtn && sidebar) {
        menuBtn.addEventListener("click", function () {
            closeTocSheet();
            var open = sidebar.classList.toggle("open");
            if (backdrop) backdrop.classList.toggle("show", open);
        });
    }
    if (backdrop) {
        backdrop.addEventListener("click", closeSidebar);
    }

    // 3. 移动端悬浮目录面板
    var tocFab = document.querySelector("[data-toc-fab]");
    var tocSheet = document.querySelector("[data-toc-sheet]");
    var tocBackdrop = document.querySelector("[data-toc-backdrop]");
    var tocClose = document.querySelector("[data-toc-close]");

    function closeTocSheet() {
        if (tocSheet) tocSheet.classList.remove("open");
        if (tocBackdrop) tocBackdrop.classList.remove("show");
    }

    if (tocFab && tocSheet) {
        tocFab.addEventListener("click", function () {
            closeSidebar();
            var open = tocSheet.classList.toggle("open");
            if (tocBackdrop) tocBackdrop.classList.toggle("show", open);
        });
    }
    if (tocBackdrop) tocBackdrop.addEventListener("click", closeTocSheet);
    if (tocClose) tocClose.addEventListener("click", closeTocSheet);
    if (tocSheet) {
        tocSheet.addEventListener("click", function (e) {
            if (e.target && e.target.closest("a")) closeTocSheet();
        });
    }

    document.addEventListener("keydown", function (e) {
        if (e.key === "Escape") {
            closeSidebar();
            closeTocSheet();
        }
    });

    // 4. 代码块复制按钮（包一层 .code-wrap，防止横向滚动时按钮跟着滑走）
    function addCopyButtons() {
        var blocks = document.querySelectorAll(".prose pre");
        Array.prototype.forEach.call(blocks, function (pre) {
            if (pre.parentElement && pre.parentElement.classList.contains("code-wrap")) return;
            var wrap = document.createElement("div");
            wrap.className = "code-wrap";
            pre.parentNode.insertBefore(wrap, pre);
            wrap.appendChild(pre);

            var btn = document.createElement("button");
            btn.type = "button";
            btn.className = "copy-btn";
            btn.textContent = "复制";
            btn.addEventListener("click", function () {
                var code = pre.querySelector("code");
                var text = code ? code.innerText : pre.innerText;
                function done() {
                    btn.textContent = "已复制";
                    btn.classList.add("done");
                    setTimeout(function () {
                        btn.textContent = "复制";
                        btn.classList.remove("done");
                    }, 1500);
                }
                if (navigator.clipboard && navigator.clipboard.writeText) {
                    navigator.clipboard.writeText(text).then(done, function () {
                        fallbackCopy(text);
                        done();
                    });
                } else {
                    fallbackCopy(text);
                    done();
                }
            });
            wrap.appendChild(btn);
        });
    }

    function fallbackCopy(text) {
        var ta = document.createElement("textarea");
        ta.value = text;
        ta.style.position = "fixed";
        ta.style.opacity = "0";
        document.body.appendChild(ta);
        ta.select();
        try {
            document.execCommand("copy");
        } catch (e) {}
        document.body.removeChild(ta);
    }

    // 5. 页内目录高亮当前章节（桌面端与移动端悬浮面板同步高亮）
    function initTocHighlight() {
        var links = Array.prototype.slice.call(
            document.querySelectorAll(".toc a[href^='#'], .toc-sheet a[href^='#']")
        );
        if (!links.length) return;
        var targets = [];
        var seen = {};
        links.forEach(function (a) {
            var id = decodeURIComponent(a.getAttribute("href").slice(1));
            if (seen[id]) return;
            var el = document.getElementById(id);
            if (el) {
                seen[id] = true;
                targets.push({ id: id, el: el });
            }
        });
        if (!targets.length) return;

        var ticking = false;
        function update() {
            ticking = false;
            var pos = window.scrollY + 90;
            var current = targets[0];
            if (window.innerHeight + window.scrollY >= document.documentElement.scrollHeight - 40) {
                current = targets[targets.length - 1];
            } else {
                for (var i = 0; i < targets.length; i++) {
                    if (targets[i].el.offsetTop <= pos) current = targets[i];
                }
            }
            links.forEach(function (a) {
                var id = decodeURIComponent(a.getAttribute("href").slice(1));
                a.classList.toggle("active", id === current.id);
            });
        }
        window.addEventListener("scroll", function () {
            if (!ticking) {
                ticking = true;
                window.requestAnimationFrame(update);
            }
        }, { passive: true });
        update();
    }

    function init() {
        addCopyButtons();
        initTocHighlight();
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", init);
    } else {
        init();
    }
})();
