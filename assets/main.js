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

    // 窗口拉宽到桌面布局时关闭移动端抽屉，避免残留 open 状态
    window.addEventListener("resize", function () {
        if (window.innerWidth > 860) closeSidebar();
        if (window.innerWidth > 1080) closeTocSheet();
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

        // 只在正文区域内查找锚点，避免与页面骨架（如 main/title/body）的 id 冲突
        var prose = document.querySelector(".prose");
        var proseIds = Object.create(null);
        if (prose) {
            var withIds = prose.querySelectorAll("[id]");
            for (var j = 0; j < withIds.length; j++) {
                if (!proseIds[withIds[j].id]) {
                    proseIds[withIds[j].id] = withIds[j];
                }
            }
        }

        var targets = [];
        var seen = Object.create(null);
        links.forEach(function (a) {
            var id = decodeURIComponent(a.getAttribute("href").slice(1));
            if (seen[id]) return;
            var el = proseIds[id] || document.getElementById(id);
            if (el) {
                seen[id] = true;
                targets.push({ id: id, el: el });
            }
        });
        if (!targets.length) return;

        var ticking = false;
        function scheduleUpdate() {
            if (ticking) return;
            ticking = true;
            window.requestAnimationFrame(update);
        }

        function update() {
            ticking = false;
            var scrollY = window.scrollY;
            var pos = scrollY + 90;
            var tops = [];
            for (var i = 0; i < targets.length; i++) {
                tops[i] = targets[i].el.getBoundingClientRect().top + scrollY;
            }

            var current = targets[0];
            var bestTop = -Infinity;
            for (var k = 0; k < targets.length; k++) {
                if (tops[k] <= pos && tops[k] >= bestTop) {
                    bestTop = tops[k];
                    current = targets[k];
                }
            }

            // 滚动到页面底部时高亮最后一节（页面不可滚动时保持在第一节）
            if (scrollY > 0 && window.innerHeight + scrollY >= document.documentElement.scrollHeight - 40) {
                var last = targets[0];
                var lastTop = -Infinity;
                for (var m = 0; m < targets.length; m++) {
                    if (tops[m] >= lastTop) {
                        lastTop = tops[m];
                        last = targets[m];
                    }
                }
                current = last;
            }

            links.forEach(function (a) {
                var id = decodeURIComponent(a.getAttribute("href").slice(1));
                a.classList.toggle("active", id === current.id);
            });
        }

        window.addEventListener("scroll", scheduleUpdate, { passive: true });
        window.addEventListener("resize", scheduleUpdate, { passive: true });
        update();
    }

    // 6. 修复 tree-sitter-zig 在独立代码片段中将保留关键字误判为变量的问题（如 defer / const / var / else）
    function fixZigKeywordHighlights() {
        var keywords = {
            defer: true,
            errdefer: true,
            const: true,
            var: true,
            else: true,
            if: true,
            while: true,
            for: true,
            switch: true,
            return: true,
            break: true,
            continue: true,
            try: true,
            catch: true,
            orelse: true,
            fn: true,
            pub: true,
            struct: true,
            enum: true,
            union: true,
            error: true,
            comptime: true,
            inline: true,
            noinline: true,
            extern: true,
            export: true,
            packed: true,
            test: true,
            and: true,
            or: true,
        };
        var spans = document.querySelectorAll(".prose pre code.zig span.variable");
        for (var i = 0; i < spans.length; i++) {
            var span = spans[i];
            if (
                span.classList.contains("variable_member") ||
                span.classList.contains("function_call") ||
                span.classList.contains("function_builtin")
            ) {
                continue;
            }
            if (Object.prototype.hasOwnProperty.call(keywords, span.textContent)) {
                var prev = span.previousSibling;
                while (prev && prev.nodeType === 3 && !prev.nodeValue.trim()) {
                    prev = prev.previousSibling;
                }
                if (prev && prev.textContent && prev.textContent.trim() === ".") {
                    continue;
                }
                span.className = "keyword";
            }
        }
    }

    function init() {
        addCopyButtons();
        fixZigKeywordHighlights();
        initTocHighlight();
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", init);
    } else {
        init();
    }
})();
