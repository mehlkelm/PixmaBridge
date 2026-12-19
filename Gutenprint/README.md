# Vendored Gutenprint

The Canon print engine of [Gutenprint](https://gimp-print.sourceforge.io), licensed under
the GNU GPL version 2 or later (see `COPYING`). Anything that links this framework is
covered by that license when distributed.

Source: `git.code.sf.net/p/gimp-print/source`, commit `63d1118` (5.3.6 development).

- `libgutenprint/`: the library core, the `color-traditional` module and the `canon` driver
  from `src/main`, unmodified except `module.c`, where the static module list is cut down
  to those two.
- `include/gutenprint/`: the library headers; `gutenprint-version.h` is generated from its
  `.in` template.
- `config.h`: written by hand in place of the autoconf output.
- `GutenprintData.bundle/`: the XML data the engine loads at run time (`src/xml`).
- `Engine.c`, `Gutenprint.h`: this project's own narrow interface to the engine.
