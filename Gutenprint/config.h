/* Hand-written build configuration for the vendored libgutenprint (see README.md). */
#ifndef GUTENPRINT_CONFIG_H
#define GUTENPRINT_CONFIG_H

#define HAVE_LIMITS_H 1
#define HAVE_LOCALE_H 1
#define HAVE_STDARG_H 1
#define HAVE_DECL_STRDUP 1
#define HAVE_DECL_STRNDUP 1
#define HAVE_UNISTD_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1

#define PACKAGE "gutenprint"
#define VERSION "5.3.6"
#define PACKAGE_VERSION "5.3.6"
#define GUTENPRINT_RELEASE_VERSION "5.3"
#define RELEASE_DATE "09 Dec 2026"
#define PACKAGE_NAME "gutenprint"
#define PACKAGE_STRING "gutenprint 5.3.6"
#define PACKAGE_BUGREPORT "gimp-print-devel@lists.sourceforge.net"

/* The data files live in the framework bundle; the path is supplied at run time. */
#define PKGXMLDATADIR "/var/empty"
#define PKGMODULEDIR "/var/empty"

#endif
