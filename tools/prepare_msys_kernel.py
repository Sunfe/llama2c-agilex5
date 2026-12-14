#!/usr/bin/env python3
"""Apply narrowly scoped MSYS2 host-tool fixes to the pinned kernel sources.

Only build-host parsing/output names change; kernel configuration and target
code remain intact. Unknown source revisions are rejected instead of patched.
"""
import argparse
import hashlib
from pathlib import Path

PATCHES = (
    (
        'scripts/as-version.sh',
        '431def986dc25a7228c54f0be86bb6e787bf0b0b85f361baa8fcba38320b779d',
        'version=${version%-*}',
        '# Windows binutils prints CRLF; trim the suffix before shell arithmetic.\n'
        'version=${version%%[!0-9.]*}'
    ),
    (
        'scripts/basic/fixdep.c',
        '512a85c24ca2cdd44d1d652e071abc6650cf4776e21979e0a08b421178f59590',
        '\tbuf = read_file(depfile);\n\tparse_dep_file(buf, target);',
        r'''	buf = read_file(depfile);
#ifdef __CYGWIN__
	/* Windows-hosted cross GCC writes CRLF dependency files. */
	{
		char *src = buf, *dst = buf;
		while (*src) {
			if (isalpha((unsigned char)src[0]) && src[1] == ':' &&
			    (src[2] == '/' || src[2] == '\\')) {
				char drive = *src;
				*dst++ = '/';
				*dst++ = tolower((unsigned char)drive);
				src += 2;
				while (*src && !isspace((unsigned char)*src)) {
					*dst++ = *src == '\\' ? '/' : *src;
					src++;
				}
				continue;
			}
			if (*src != '\r')
				*dst++ = *src;
			src++;
		}
		*dst = 0;
	}
#endif
	parse_dep_file(buf, target);'''
    ),
    (
        'scripts/Makefile.host',
        '129133d5fc245f72cc8260b9e81af93342ef7677b412242076f44ccbb9112d75',
        '',
        r'''
# MSYS2 host GCC appends .exe; Kbuild prerequisites use suffixless names.
ifneq ($(filter MSYS% MINGW%,$(shell uname -s)),)
cmd_host-csingle += && mv -f $@.exe $@
cmd_host-cmulti += && mv -f $@.exe $@
cmd_host-cxxmulti += && mv -f $@.exe $@
endif
'''
    ),
)


CASE_PAIRS = (('include/uapi/linux/netfilter/xt_CONNMARK.h', 'include/uapi/linux/netfilter/xt_connmark.h'),
 ('include/uapi/linux/netfilter/xt_DSCP.h', 'include/uapi/linux/netfilter/xt_dscp.h'),
 ('include/uapi/linux/netfilter/xt_MARK.h', 'include/uapi/linux/netfilter/xt_mark.h'),
 ('include/uapi/linux/netfilter/xt_RATEEST.h', 'include/uapi/linux/netfilter/xt_rateest.h'),
 ('include/uapi/linux/netfilter/xt_TCPMSS.h', 'include/uapi/linux/netfilter/xt_tcpmss.h'),
 ('include/uapi/linux/netfilter_ipv4/ipt_ECN.h', 'include/uapi/linux/netfilter_ipv4/ipt_ecn.h'),
 ('include/uapi/linux/netfilter_ipv4/ipt_TTL.h', 'include/uapi/linux/netfilter_ipv4/ipt_ttl.h'),
 ('include/uapi/linux/netfilter_ipv6/ip6t_HL.h', 'include/uapi/linux/netfilter_ipv6/ip6t_hl.h'),
 ('net/netfilter/xt_DSCP.c', 'net/netfilter/xt_dscp.c'),
 ('net/netfilter/xt_HL.c', 'net/netfilter/xt_hl.c'),
 ('net/netfilter/xt_RATEEST.c', 'net/netfilter/xt_rateest.c'),
 ('net/netfilter/xt_TCPMSS.c', 'net/netfilter/xt_tcpmss.c'),
 ('tools/memory-model/litmus-tests/Z6.0+pooncelock+poonceLock+pombonce.litmus',
  'tools/memory-model/litmus-tests/Z6.0+pooncelock+pooncelock+pombonce.litmus'))


def check_case_paths(kernel):
    for first, second in CASE_PAIRS:
        left, right = kernel / first, kernel / second
        if not left.is_file() or not right.is_file() or left.samefile(right):
            raise RuntimeError("Kernel source filenames lost their case distinction: {} / {}. "
                               "Extract a fresh MSYS2 tree with tools/prepare_deps.py; "
                               "do not reuse an extraction from a case-insensitive directory.".format(first, second))


def prepare(kernel, check=False):
    changes = []
    legacy_after = {
        'scripts/basic/fixdep.c': r'''	buf = read_file(depfile);
#ifdef __CYGWIN__
	/* Windows-hosted cross GCC writes CRLF dependency files. */
	{
		char *src = buf, *dst = buf;
		while (*src) {
			if (isalpha((unsigned char)src[0]) && src[1] == ':' && src[2] == '/') {
				*dst++ = '/';
				*dst++ = tolower((unsigned char)*src);
				src += 2;
			}
			if (*src != '\r')
				*dst++ = *src;
			src++;
		}
		*dst = 0;
	}
#endif
	parse_dep_file(buf, target);'''
    }
    for relative, expected, before, after in PATCHES:
        path = kernel / relative
        content = path.read_text()
        if after in content:
            original = content.replace(after, before, 1)
            if hashlib.sha256(original.encode()).hexdigest() == expected:
                continue
        if relative in legacy_after and legacy_after[relative] in content:
            original = content.replace(legacy_after[relative], before, 1)
            if hashlib.sha256(original.encode()).hexdigest() == expected:
                changes.append((path, content.replace(legacy_after[relative], after, 1)))
                continue
        if hashlib.sha256(content.encode()).hexdigest() != expected or (before and content.count(before) != 1):
            raise RuntimeError("Unsupported/modified kernel host source: {}".format(path))
        changes.append((path, content.replace(before, after, 1) if before else content + after))
    if check and changes:
        raise RuntimeError("Kernel needs MSYS2 host-tool preparation; rerun without --check.")
    for path, content in changes:
        path.write_bytes(content.encode())
        print("MSYS2 host fix: {}".format(path), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kernel", type=Path)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    try:
        check_case_paths(args.kernel)
        prepare(args.kernel, args.check)
    except (OSError, RuntimeError) as error:
        parser.exit(1, "Error: {}\n".format(error))
