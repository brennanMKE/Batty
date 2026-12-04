// Full-size viewer for the Backgrounds page. Without JavaScript each thumbnail
// still links to its full-size file.
(() => {
    const sets = [...document.querySelectorAll(".bg-set")].map((section) => ({
        name: section.querySelector("h2")?.textContent.trim() ?? "",
        images: [...section.querySelectorAll(".bg-image")].map((figure) => {
            const link = figure.querySelector("a");
            return {
                link,
                full: link.href,
                thumb: figure.querySelector("img").src,
                title: figure.querySelector(".bg-title")?.textContent.trim() ?? "",
            };
        }),
    }));
    if (!sets.length || typeof HTMLDialogElement !== "function") return;

    const dialog = document.createElement("dialog");
    dialog.className = "bg-viewer";
    dialog.setAttribute("aria-label", "Background image");
    dialog.innerHTML = `
        <div class="bg-viewer-stage">
            <img class="bg-viewer-thumb" alt="">
            <img class="bg-viewer-full" alt="">
            <div class="bg-viewer-loading" aria-hidden="true"></div>
        </div>
        <button class="bg-viewer-nav bg-viewer-prev" type="button" aria-label="Previous image">‹</button>
        <button class="bg-viewer-nav bg-viewer-next" type="button" aria-label="Next image">›</button>
        <button class="bg-viewer-close" type="button" aria-label="Close">×</button>
        <div class="bg-viewer-bar">
            <span class="bg-viewer-caption" aria-live="polite"></span>
            <a class="bg-viewer-open" target="_blank" rel="noopener">Open full size</a>
        </div>`;
    document.body.append(dialog);

    const stage = dialog.querySelector(".bg-viewer-stage");
    const thumbImg = dialog.querySelector(".bg-viewer-thumb");
    const fullImg = dialog.querySelector(".bg-viewer-full");
    const caption = dialog.querySelector(".bg-viewer-caption");
    const openLink = dialog.querySelector(".bg-viewer-open");
    let set = null;
    let index = 0;
    let preload = null;

    function show(i) {
        const n = set.images.length;
        index = (i + n) % n;
        const im = set.images[index];
        stage.classList.add("is-loading");
        fullImg.classList.remove("is-ready");
        thumbImg.src = im.thumb;
        thumbImg.alt = im.title;
        fullImg.alt = im.title;
        fullImg.src = im.full;
        caption.textContent = `${set.name}: ${im.title} (${index + 1} of ${n})`;
        openLink.href = im.full;
    }

    fullImg.addEventListener("load", () => {
        if (fullImg.src !== set?.images[index].full) return;
        fullImg.classList.add("is-ready");
        stage.classList.remove("is-loading");
        // Full images are several MB each, so warm only the next one.
        preload = new Image();
        preload.src = set.images[(index + 1) % set.images.length].full;
    });

    function open(s, i) {
        set = s;
        show(i);
        dialog.showModal();
    }

    dialog.addEventListener("close", () => {
        set?.images[index].link.focus();
        fullImg.removeAttribute("src");
        thumbImg.removeAttribute("src");
        preload = null;
    });

    dialog.querySelector(".bg-viewer-prev").addEventListener("click", () => show(index - 1));
    dialog.querySelector(".bg-viewer-next").addEventListener("click", () => show(index + 1));
    dialog.querySelector(".bg-viewer-close").addEventListener("click", () => dialog.close());
    dialog.addEventListener("click", (e) => {
        if (e.target === dialog || e.target === stage) dialog.close();
    });
    dialog.addEventListener("keydown", (e) => {
        if (e.key === "ArrowLeft") { e.preventDefault(); show(index - 1); }
        else if (e.key === "ArrowRight") { e.preventDefault(); show(index + 1); }
        else if (e.key === "Home") { e.preventDefault(); show(0); }
        else if (e.key === "End") { e.preventDefault(); show(set.images.length - 1); }
    });

    let touchX = null;
    dialog.addEventListener("touchstart", (e) => {
        touchX = e.touches.length === 1 ? e.touches[0].clientX : null;
    }, { passive: true });
    dialog.addEventListener("touchend", (e) => {
        if (touchX === null) return;
        const dx = e.changedTouches[0].clientX - touchX;
        touchX = null;
        if (Math.abs(dx) > 50) show(index + (dx < 0 ? 1 : -1));
    });

    for (const s of sets) {
        s.images.forEach((im, i) => {
            im.link.addEventListener("click", (e) => {
                if (e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
                e.preventDefault();
                open(s, i);
            });
        });
    }
})();
