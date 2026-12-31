/* ZNotes 交互：主题切换、侧边栏抽屉、代码复制（固定右上角）、页内目录高亮、移动端悬浮目录与全站搜索 */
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

    var closeSearchFn = null;

    document.addEventListener("keydown", function (e) {
        if (e.key === "Escape") {
            if (closeSearchFn && closeSearchFn()) {
                return;
            }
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

    // 7. 全站搜索弹层（懒加载 search-index.json，支持中英文/代码组合检索与键盘导航）
    function initSearch() {
        var modal = document.querySelector("[data-search-modal]");
        var openBtn = document.querySelector("[data-search-open]");
        var input = document.querySelector("[data-search-input]");
        var clearBtn = document.querySelector("[data-search-clear]");
        var resultsEl = document.querySelector("[data-search-results]");
        var countEl = document.querySelector("[data-search-count]");
        if (!modal || !openBtn || !input || !resultsEl) return;

        var indexUrl = modal.getAttribute("data-search-index") || "search-index.json";
        var baseUrl = modal.getAttribute("data-base-url") || "/";
        if (baseUrl.charAt(baseUrl.length - 1) !== "/") baseUrl += "/";

        var quickTerms = ["std.Io", "Allocator", "comptime", "build.zig", "HTTP", "Mini-Pi", "errdefer"];
        var indexData = null;
        var indexPromise = null;
        var loadError = false;
        var activeIndex = -1;
        var currentLinks = [];
        var lastTrigger = null;

        function resolveUrl(relPath) {
            var clean = (relPath || "").replace(/^\/+/, "");
            return baseUrl + clean;
        }

        function isOpen() {
            return !modal.hidden;
        }

        function isTypingTarget(el) {
            if (!el) return false;
            var tag = el.tagName;
            return tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT" || el.isContentEditable;
        }

        function prepareDoc(raw) {
            var title = raw.t || "";
            var section = raw.s || "";
            var desc = raw.d || "";
            var sections = (raw.h || []).map(function (sec) {
                var ht = sec.t || "";
                var p = sec.p || "";
                var c = sec.c || "";
                return {
                    t: ht,
                    id: sec.id || "",
                    p: p,
                    c: c,
                    tLow: ht.toLowerCase(),
                    pLow: p.toLowerCase(),
                    cLow: c.toLowerCase(),
                };
            });
            var allParts = [title, section, desc];
            for (var i = 0; i < sections.length; i++) {
                allParts.push(sections[i].t, sections[i].p, sections[i].c);
            }
            return {
                t: title,
                u: raw.u || "",
                s: section,
                d: desc,
                h: sections,
                tLow: title.toLowerCase(),
                sLow: section.toLowerCase(),
                dLow: desc.toLowerCase(),
                allLow: allParts.join("\n").toLowerCase(),
                isOverview: raw.u === "" || sections.length === 0,
            };
        }

        function ensureIndex() {
            if (indexData) return Promise.resolve(indexData);
            if (indexPromise) return indexPromise;
            loadError = false;
            indexPromise = fetch(indexUrl, { credentials: "same-origin" })
                .then(function (res) {
                    if (!res.ok) throw new Error("HTTP " + res.status);
                    return res.json();
                })
                .then(function (rawList) {
                    indexData = Array.isArray(rawList) ? rawList.map(prepareDoc) : [];
                    return indexData;
                })
                .catch(function (err) {
                    loadError = true;
                    indexPromise = null;
                    throw err;
                });
            return indexPromise;
        }

        function parseTerms(query) {
            var raw = query.trim().toLowerCase().split(/\s+/);
            var terms = [];
            var seen = Object.create(null);
            for (var i = 0; i < raw.length; i++) {
                var tok = raw[i];
                if (!tok || seen[tok]) continue;
                seen[tok] = true;
                terms.push(tok);
            }
            return terms;
        }

        function mergeRanges(ranges) {
            if (ranges.length <= 1) return ranges;
            ranges.sort(function (a, b) {
                return a[0] - b[0] || a[1] - b[1];
            });
            var merged = [ranges[0]];
            for (var i = 1; i < ranges.length; i++) {
                var last = merged[merged.length - 1];
                if (ranges[i][0] <= last[1]) {
                    if (ranges[i][1] > last[1]) last[1] = ranges[i][1];
                } else {
                    merged.push(ranges[i]);
                }
            }
            return merged;
        }

        function appendHighlighted(parent, text, terms) {
            if (!text) return;
            if (!terms.length) {
                parent.appendChild(document.createTextNode(text));
                return;
            }
            var low = text.toLowerCase();
            var ranges = [];
            for (var i = 0; i < terms.length; i++) {
                var term = terms[i];
                var from = 0;
                while (from < low.length) {
                    var idx = low.indexOf(term, from);
                    if (idx === -1) break;
                    ranges.push([idx, idx + term.length]);
                    from = idx + Math.max(term.length, 1);
                    if (ranges.length >= 40) break;
                }
            }
            if (!ranges.length) {
                parent.appendChild(document.createTextNode(text));
                return;
            }
            ranges = mergeRanges(ranges);
            var cursor = 0;
            for (var j = 0; j < ranges.length; j++) {
                var start = ranges[j][0];
                var end = ranges[j][1];
                if (start > cursor) {
                    parent.appendChild(document.createTextNode(text.slice(cursor, start)));
                }
                var mark = document.createElement("mark");
                mark.textContent = text.slice(start, end);
                parent.appendChild(mark);
                cursor = end;
            }
            if (cursor < text.length) {
                parent.appendChild(document.createTextNode(text.slice(cursor)));
            }
        }

        function buildSnippet(text, low, terms) {
            if (!text) return "";
            var firstIdx = -1;
            for (var i = 0; i < terms.length; i++) {
                var idx = low.indexOf(terms[i]);
                if (idx !== -1 && (firstIdx === -1 || idx < firstIdx)) {
                    firstIdx = idx;
                }
            }
            var maxLen = 112;
            if (firstIdx === -1) {
                return text.length > maxLen ? text.slice(0, maxLen) + "…" : text;
            }
            var start = Math.max(0, firstIdx - 32);
            var end = Math.min(text.length, start + maxLen);
            if (end - start < maxLen && start > 0) {
                start = Math.max(0, end - maxLen);
            }
            var piece = text.slice(start, end).trim();
            if (start > 0) piece = "…" + piece;
            if (end < text.length) piece = piece + "…";
            return piece;
        }

        function scoreDoc(doc, terms, fullLow) {
            for (var i = 0; i < terms.length; i++) {
                if (doc.allLow.indexOf(terms[i]) === -1) return null;
            }

            var score = 0;
            if (doc.tLow.indexOf(fullLow) !== -1) score += 45;
            if (doc.dLow.indexOf(fullLow) !== -1) score += 20;

            var titleMatched = false;
            var descMatched = false;
            for (var t = 0; t < terms.length; t++) {
                var term = terms[t];
                if (doc.tLow.indexOf(term) !== -1) {
                    score += 100;
                    titleMatched = true;
                }
                if (doc.dLow.indexOf(term) !== -1) {
                    score += 45;
                    descMatched = true;
                }
                if (doc.sLow.indexOf(term) !== -1) {
                    score += 20;
                }
            }

            var bestSec = null;
            var bestSecScore = -1;
            var bestSecKind = "prose";
            var secHits = [];

            for (var s = 0; s < doc.h.length; s++) {
                var sec = doc.h[s];
                var secScore = 0;
                var allInSec = true;
                var hitHeading = false;
                var hitProse = false;
                var hitCode = false;

                for (var k = 0; k < terms.length; k++) {
                    var tk = terms[k];
                    var inH = sec.tLow.indexOf(tk) !== -1;
                    var inP = sec.pLow.indexOf(tk) !== -1;
                    var inC = sec.cLow.indexOf(tk) !== -1;
                    if (!inH && !inP && !inC) {
                        allInSec = false;
                        continue;
                    }
                    if (inH) {
                        secScore += 60;
                        hitHeading = true;
                    }
                    if (inP) {
                        secScore += 22;
                        hitProse = true;
                    }
                    if (inC) {
                        secScore += 10;
                        hitCode = true;
                    }
                }

                if (secScore > 0) {
                    if (allInSec && terms.length > 1) secScore += 35;
                    var kind = hitProse ? "prose" : hitCode ? "code" : "heading";
                    if (secScore > bestSecScore) {
                        bestSecScore = secScore;
                        bestSec = sec;
                        bestSecKind = kind;
                    }
                    if (sec.t && sec.id) {
                        secHits.push({ sec: sec, score: secScore, hitHeading: hitHeading });
                    }
                }
            }

            score += Math.min(bestSecScore > 0 ? bestSecScore : 0, 220);
            if (!doc.isOverview) score += 2;

            secHits.sort(function (a, b) {
                return (b.hitHeading ? 1 : 0) - (a.hitHeading ? 1 : 0) || b.score - a.score;
            });

            var extraLinks = [];
            for (var e = 0; e < secHits.length; e++) {
                var candidate = secHits[e].sec;
                if (bestSec && candidate.id === bestSec.id) continue;
                extraLinks.push(candidate);
                if (extraLinks.length >= 2) break;
            }

            var snippetText = "";
            var snippetIsCode = false;
            if (bestSec && bestSecKind === "prose") {
                snippetText = buildSnippet(bestSec.p, bestSec.pLow, terms);
            } else if (bestSec && bestSecKind === "code") {
                snippetText = buildSnippet(bestSec.c, bestSec.cLow, terms);
                snippetIsCode = true;
            } else if (descMatched && doc.d) {
                snippetText = buildSnippet(doc.d, doc.dLow, terms);
            } else if (doc.d && !titleMatched) {
                snippetText = buildSnippet(doc.d, doc.dLow, terms);
            } else if (doc.d) {
                snippetText = doc.d;
            }

            return {
                doc: doc,
                score: score,
                bestSec: bestSec,
                snippet: snippetText,
                snippetIsCode: snippetIsCode,
                extraLinks: extraLinks,
            };
        }

        function setActive(nextIdx) {
            if (!currentLinks.length) {
                activeIndex = -1;
                return;
            }
            if (nextIdx < 0) nextIdx = currentLinks.length - 1;
            if (nextIdx >= currentLinks.length) nextIdx = 0;
            activeIndex = nextIdx;
            for (var i = 0; i < currentLinks.length; i++) {
                var item = currentLinks[i].el;
                var selected = i === activeIndex;
                item.classList.toggle("active", selected);
                item.setAttribute("aria-selected", selected ? "true" : "false");
                if (selected) {
                    item.scrollIntoView({ block: "nearest" });
                }
            }
        }

        function renderEmptyState() {
            resultsEl.innerHTML = "";
            currentLinks = [];
            activeIndex = -1;
            if (countEl) countEl.textContent = indexData ? indexData.length + " 篇笔记" : "";

            var wrap = document.createElement("div");
            wrap.className = "search-quick";

            var title = document.createElement("div");
            title.className = "search-quick-title";
            title.textContent = "常用关键词";
            wrap.appendChild(title);

            var chips = document.createElement("div");
            chips.className = "search-chips";
            for (var i = 0; i < quickTerms.length; i++) {
                var term = quickTerms[i];
                var chip = document.createElement("button");
                chip.type = "button";
                chip.className = "search-chip";
                chip.textContent = term;
                chip.addEventListener("click", function (ev) {
                    input.value = ev.currentTarget.textContent;
                    runSearch();
                    input.focus();
                });
                chips.appendChild(chip);
            }
            wrap.appendChild(chips);

            var hint = document.createElement("div");
            hint.className = "search-state-hint";
            hint.style.marginTop = "14px";
            hint.textContent = "支持多关键词空格组合，覆盖标题、小节、正文与代码块。";
            wrap.appendChild(hint);

            resultsEl.appendChild(wrap);
        }

        function renderMessage(mainText, hintText) {
            resultsEl.innerHTML = "";
            currentLinks = [];
            activeIndex = -1;
            if (countEl) countEl.textContent = "";

            var box = document.createElement("div");
            box.className = "search-state";
            var p = document.createElement("div");
            p.textContent = mainText;
            box.appendChild(p);
            if (hintText) {
                var hint = document.createElement("div");
                hint.className = "search-state-hint";
                hint.textContent = hintText;
                box.appendChild(hint);
            }
            resultsEl.appendChild(box);
        }

        function renderResults(query, terms, hits) {
            resultsEl.innerHTML = "";
            currentLinks = [];
            activeIndex = -1;

            if (!hits.length) {
                renderMessage("未找到与「" + query.trim() + "」相关的内容", "试试更短的关键词，或用空格拆分多个词。");
                return;
            }

            var maxShow = 15;
            var shown = hits.slice(0, maxShow);
            if (countEl) {
                countEl.textContent =
                    hits.length > maxShow
                        ? "前 " + maxShow + " / 共 " + hits.length + " 篇"
                        : hits.length + " 篇结果";
            }

            var frag = document.createDocumentFragment();
            for (var i = 0; i < shown.length; i++) {
                var hit = shown[i];
                var doc = hit.doc;
                var targetHash = hit.bestSec && hit.bestSec.id ? "#" + hit.bestSec.id : "";
                var href = resolveUrl(doc.u + targetHash);

                var item = document.createElement("div");
                item.className = "search-item";
                item.setAttribute("role", "option");
                item.setAttribute("aria-selected", "false");

                var mainLink = document.createElement("a");
                mainLink.className = "search-item-main";
                mainLink.href = href;

                var head = document.createElement("div");
                head.className = "search-item-head";

                var titleEl = document.createElement("div");
                titleEl.className = "search-item-title";
                appendHighlighted(titleEl, doc.t || doc.u, terms);
                head.appendChild(titleEl);

                if (doc.s) {
                    var secBadge = document.createElement("span");
                    secBadge.className = "search-item-section";
                    secBadge.textContent = doc.s;
                    head.appendChild(secBadge);
                }
                mainLink.appendChild(head);

                if (hit.bestSec && hit.bestSec.t) {
                    var sub = document.createElement("div");
                    sub.className = "search-item-sub";
                    var hashMark = document.createElement("span");
                    hashMark.textContent = "#";
                    sub.appendChild(hashMark);
                    var subTitle = document.createElement("span");
                    appendHighlighted(subTitle, hit.bestSec.t, terms);
                    sub.appendChild(subTitle);
                    if (hit.snippetIsCode) {
                        var badge = document.createElement("span");
                        badge.className = "search-item-badge";
                        badge.textContent = "代码";
                        sub.appendChild(badge);
                    }
                    mainLink.appendChild(sub);
                } else if (hit.snippetIsCode) {
                    var codeSub = document.createElement("div");
                    codeSub.className = "search-item-sub";
                    var cBadge = document.createElement("span");
                    cBadge.className = "search-item-badge";
                    cBadge.textContent = "代码命中";
                    codeSub.appendChild(cBadge);
                    mainLink.appendChild(codeSub);
                }

                if (hit.snippet) {
                    var snippetEl = document.createElement("div");
                    snippetEl.className = hit.snippetIsCode ? "search-item-snippet is-code" : "search-item-snippet";
                    appendHighlighted(snippetEl, hit.snippet, terms);
                    mainLink.appendChild(snippetEl);
                }

                item.appendChild(mainLink);

                if (hit.extraLinks.length) {
                    var subLinks = document.createElement("div");
                    subLinks.className = "search-sublinks";
                    for (var j = 0; j < hit.extraLinks.length; j++) {
                        var extra = hit.extraLinks[j];
                        var a = document.createElement("a");
                        a.className = "search-sublink";
                        a.href = resolveUrl(doc.u + "#" + extra.id);
                        a.appendChild(document.createTextNode("# "));
                        appendHighlighted(a, extra.t, terms);
                        subLinks.appendChild(a);
                    }
                    item.appendChild(subLinks);
                }

                (function (idx) {
                    item.addEventListener("mouseenter", function () {
                        setActive(idx);
                    });
                })(i);

                frag.appendChild(item);
                currentLinks.push({ el: item, href: href });
            }

            resultsEl.appendChild(frag);
            setActive(0);
        }

        function runSearch() {
            var query = input.value;
            if (clearBtn) clearBtn.hidden = !query.length;
            var terms = parseTerms(query);

            if (!terms.length) {
                renderEmptyState();
                return;
            }
            if (!indexData) {
                if (loadError) {
                    renderMessage("搜索索引加载失败", "请确认已运行 zig run tools/gen_search_index.zig 或稍后重试。");
                } else {
                    renderMessage("正在加载搜索索引…", "");
                }
                return;
            }

            var fullLow = query.trim().toLowerCase();
            var hits = [];
            for (var i = 0; i < indexData.length; i++) {
                var result = scoreDoc(indexData[i], terms, fullLow);
                if (result) hits.push(result);
            }
            hits.sort(function (a, b) {
                return b.score - a.score;
            });
            renderResults(query, terms, hits);
        }

        function openSearch(trigger) {
            if (isOpen()) {
                input.focus();
                return;
            }
            closeSidebar();
            closeTocSheet();
            lastTrigger = trigger || document.activeElement;
            modal.hidden = false;
            document.body.classList.add("search-open");
            openBtn.setAttribute("aria-expanded", "true");

            if (clearBtn) clearBtn.hidden = !input.value.length;
            if (!indexData) {
                if (parseTerms(input.value).length) {
                    renderMessage("正在加载搜索索引…", "");
                } else {
                    renderEmptyState();
                }
                ensureIndex()
                    .then(function () {
                        if (isOpen()) runSearch();
                    })
                    .catch(function () {
                        if (isOpen()) {
                            renderMessage(
                                "搜索索引加载失败",
                                "本地开发请先运行 zig run tools/gen_search_index.zig 生成索引。"
                            );
                        }
                    });
            } else {
                runSearch();
            }

            window.requestAnimationFrame(function () {
                input.focus();
                input.select();
            });
        }

        function closeSearch() {
            if (!isOpen()) return false;
            modal.hidden = true;
            document.body.classList.remove("search-open");
            openBtn.setAttribute("aria-expanded", "false");
            if (lastTrigger && typeof lastTrigger.focus === "function") {
                try {
                    lastTrigger.focus();
                } catch (e) {}
            }
            lastTrigger = null;
            return true;
        }

        closeSearchFn = closeSearch;

        openBtn.addEventListener("click", function () {
            openSearch(openBtn);
        });

        var closeTargets = modal.querySelectorAll("[data-search-close]");
        for (var i = 0; i < closeTargets.length; i++) {
            closeTargets[i].addEventListener("click", closeSearch);
        }

        if (clearBtn) {
            clearBtn.addEventListener("click", function () {
                input.value = "";
                runSearch();
                input.focus();
            });
        }

        input.addEventListener("input", runSearch);

        input.addEventListener("keydown", function (e) {
            if (e.isComposing) return;
            if (e.key === "ArrowDown") {
                e.preventDefault();
                setActive(activeIndex + 1);
            } else if (e.key === "ArrowUp") {
                e.preventDefault();
                setActive(activeIndex - 1);
            } else if (e.key === "Enter") {
                if (activeIndex >= 0 && currentLinks[activeIndex]) {
                    e.preventDefault();
                    var targetHref = currentLinks[activeIndex].href;
                    closeSearch();
                    window.location.href = targetHref;
                }
            }
        });

        // 点击跳转链接（特别是当前页锚点跳转）时关闭弹层
        resultsEl.addEventListener("click", function (e) {
            if (e.target && e.target.closest("a")) {
                closeSearch();
            }
        });

        // 全局快捷键：Ctrl/Cmd + K 或 /
        document.addEventListener("keydown", function (e) {
            if ((e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "k") {
                e.preventDefault();
                if (isOpen()) {
                    closeSearch();
                } else {
                    openSearch(openBtn);
                }
                return;
            }
            if (
                e.key === "/" &&
                !e.metaKey &&
                !e.ctrlKey &&
                !e.altKey &&
                !isOpen() &&
                !isTypingTarget(e.target)
            ) {
                e.preventDefault();
                openSearch(openBtn);
            }
        });
    }

    function init() {
        addCopyButtons();
        fixZigKeywordHighlights();
        initTocHighlight();
        initSearch();
    }

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", init);
    } else {
        init();
    }
})();
