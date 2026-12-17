// Edition switcher for the published book.
//
// The site holds one mdbook build per edition, side by side:
//   <site>/versions.json, <site>/5.5/..., <site>/trunk/...
// (see site/README.md). This script finds the site root from mdbook's
// path_to_root, reads versions.json and adds a selector to the menu bar
// that opens the same page in another edition. In a local build there is
// no versions.json, and only the beta note is added.
(function () {
  "use strict";

  // Beta note at the top of every page, with links to the repository and
  // to this page's source, taken from mdbook's GitHub and edit buttons
  // (book.toml: git-repository-url, edit-url-template).
  function linkOf(id) {
    var icon = document.getElementById(id);
    var a = icon && icon.closest("a");
    return a ? a.href : null;
  }
  // mdbook's {path} is relative to the book root, i.e. build/md/<page>.md,
  // the rendered copy; the source is doc/<page>.md.
  (function fixEditButton() {
    var icon = document.getElementById("git-edit-button");
    var a = icon && icon.closest("a");
    if (a) a.href = a.href.replace("/build/md/", "/doc/");
  })();
  var betaNote = null;
  (function addBetaNote() {
    var main = document.querySelector("#content main");
    if (!main) return;
    var repo = linkOf("git-repository-button");
    var edit = linkOf("git-edit-button");
    var div = document.createElement("div");
    div.className = "beta-note";
    var b = document.createElement("strong");
    b.textContent = "Beta.";
    div.appendChild(b);
    div.appendChild(document.createTextNode(
      " This book is a work in progress and may contain errors. "));
    function link(href, text) {
      var a = document.createElement("a");
      a.href = href;
      a.textContent = text;
      return a;
    }
    if (edit) {
      div.appendChild(link(edit, "Edit this page"));
      div.appendChild(document.createTextNode(repo ? " or " : "."));
    }
    if (repo) {
      div.appendChild(link(repo + "/issues", edit ? "open an issue" : "Open an issue"));
      div.appendChild(document.createTextNode(" on "));
      div.appendChild(link(repo, "GitHub"));
      div.appendChild(document.createTextNode("."));
    }
    main.insertBefore(div, main.firstChild);
    betaNote = div;
  })();

  if (typeof path_to_root === "undefined" || !window.fetch) return;

  var editionRoot = new URL(path_to_root || "./", window.location.href);
  var siteRoot = new URL("../", editionRoot);
  var here = editionRoot.pathname.replace(/\/$/, "").split("/").pop();

  function pageWithinEdition() {
    var href = window.location.href.split("#")[0];
    var page = href.slice(editionRoot.href.length);
    return page === "" ? "index.html" : page;
  }

  function go(edition) {
    var target = new URL(edition.path, siteRoot);
    var candidate = new URL(pageWithinEdition(), target);
    var hash = window.location.hash;
    fetch(candidate.href, { method: "HEAD" })
      .then(function (r) {
        window.location.href = r.ok ? candidate.href + hash : target.href;
      })
      .catch(function () { window.location.href = target.href; });
  }

  function addSelector(editions, current) {
    var buttons = document.querySelector("#menu-bar .right-buttons");
    if (!buttons) return;
    var select = document.createElement("select");
    select.className = "edition-switcher";
    select.setAttribute("aria-label", "Edition");
    select.title = "Switch edition";
    editions.forEach(function (e) {
      var opt = document.createElement("option");
      opt.value = e.name;
      opt.textContent = e.label;
      if (e === current) opt.selected = true;
      select.appendChild(opt);
    });
    select.addEventListener("change", function () {
      var e = editions.filter(function (x) { return x.name === select.value; })[0];
      if (e && e !== current) go(e);
    });
    buttons.insertBefore(select, buttons.firstChild);

    var pdf = new URL("ocaml-gc.pdf", editionRoot);
    fetch(pdf.href, { method: "HEAD" }).then(function (r) {
      if (!r.ok) return;
      var a = document.createElement("a");
      a.href = pdf.href;
      a.className = "edition-pdf";
      a.title = "This edition as a PDF";
      a.textContent = "PDF";
      buttons.insertBefore(a, select.nextSibling);
    }).catch(function () {});
  }

  function addBanner(editions, current) {
    if (!current.banner) return;
    var main = document.querySelector("#content main");
    if (!main) return;
    var stable = editions.filter(function (e) { return e.default; })[0];
    var div = document.createElement("div");
    div.className = "edition-banner";
    div.appendChild(document.createTextNode(current.banner + " "));
    if (stable && stable !== current) {
      var a = document.createElement("a");
      a.href = "#";
      a.textContent = "Read the " + stable.label + " edition.";
      a.addEventListener("click", function (ev) { ev.preventDefault(); go(stable); });
      div.appendChild(a);
    }
    main.insertBefore(div, betaNote ? betaNote.nextSibling : main.firstChild);
  }

  fetch(new URL("versions.json", siteRoot).href)
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (v) {
      if (!v || !v.editions) return;
      var current = v.editions.filter(function (e) {
        return e.path.replace(/\/$/, "") === here;
      })[0];
      if (!current) return;
      addSelector(v.editions, current);
      addBanner(v.editions, current);
    })
    .catch(function () {});
})();
