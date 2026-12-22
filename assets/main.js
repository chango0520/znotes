/* ZNotes 交互：主题切换、侧边栏抽屉、代码复制、页内目录高亮 */
(function () {
    "use strict";

    var root = document.documentElement;

    // 1. 主题：优先 localStorage，其次跟随系统
    var stored = null;
    try {
        stored = localStorage.getItem("znotes-theme");
    } catch (e) {}
    if (stored === "light" || stored === "dark") {
        root.setAttribute("data-theme", stored);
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
            root.setAttribute("data-theme", next);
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
            var open = sidebar.classList.toggle("open");
            if (backdrop) backdrop.classList.toggle("show", open);
        });
    }
    if (backdrop) {
        backdrop.addEventListener("click", closeSidebar);
    }
    document.addEventListener("keydown", function (e) {
        if (e.key === "Escape") closeSidebar();
    });

    // 3. 代码块复制按钮
    function addCopyButtons() {
        var blocks = document.querySelectorAll(".prose pre");
        Array.prototype.forEach.call(blocks, function (pre) {
            if (pre.querySelector(".copy-btn")) return;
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
            pre.appendChild(btn);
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

    // 4. 页内目录高亮当前章节
    function initTocHighlight() {
        var links = Array.prototype.slice.call(document.querySelectorAll(".toc a[href^='#']"));
        if (!links.length) return;
        var targets = links
            .map(function (a) {
                var id = decodeURIComponent(a.getAttribute("href").slice(1));
                var el = document.getElementById(id);
                return el ? { link: a, el: el } : null;
            })
            .filter(Boolean);
        if (!targets.length) return;

        var ticking = false;
        function update() {
            ticking = false;
            var pos = window.scrollY + 90;
            var current = targets[0];
            for (var i = 0; i < targets.length; i++) {
                if (targets[i].el.offsetTop <= pos) current = targets[i];
            }
            links.forEach(function (a) {
                a.classList.toggle("active", a === current.link);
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
