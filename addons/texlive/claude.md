## LaTeX (`texlive`)

TeX Live is installed read-only under `/opt/texlive` (shared with other sandboxes), and
its commands are on PATH: `pdflatex`, `lualatex`, `xelatex`, `latexmk`, `bibtex`, ...
Build with `latexmk -pdf -interaction=nonstopmode -halt-on-error main.tex` (`-lualatex`
or `-xelatex` if the document needs it).

You can't install TeX packages: `tlmgr` can't write here, and CTAN is not reachable.
Check with `kpsewhich <name>.sty` before relying on a package. If one is missing, prefer
what is installed; otherwise tell the user which package is missing (they add it on the
host). A single `.sty` file the user provides can go into the project folder.
