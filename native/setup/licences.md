Cider's package: what is in it, and under which licence
=======================================================

Nothing here comes from Apple's Safari download. The program that makes the package compares every file with Apple's package and stops
if one is the same or has the same name. Safari itself comes from the user's own copy, under Apple's licence.

| Part | Where | Licence |
| --- | --- | --- |
| cider.exe, ciderfilm.exe, Safari.exe, Cider Setup.exe | `files`, main folder | GPLv3 (this project, github.com/EuanHoll/cider) |
| ciderserver.exe | `files` | **two licences in one program**: this project and darlingserver's glue code (GPLv3), and Apple's open-source XNU kernel code (APSL 2.0). See below |
| Darling's libraries and programs, x86-64 only | `files\mac.cpio.xz` | Darling's own code GPLv3. Its about 180 parts have their own: APSL 2.0 (libc, dyld, objc4, launchd, ...), Apache 2.0 (Swift, libdispatch, ...), MIT (Cocotron), LGPL, GPLv2, BSD, ... `Darling parts, list.txt` names each with its repository and commit; `Darling parts.txt` has their texts |
| Helvetica Neue look-alike (Nimbus Sans), Mac system sounds, GCC's runtime | inside, `usr/share/licenses` has the texts | AGPLv3 with font exception; CC0; GPLv3 with runtime exception |
| Icons of Darling's programs (Adwaita) | inside | LGPLv3 or CC BY-SA 3.0 |
| Stub libraries, libsafari_compat.dylib, libsafari_media.dylib, window backends, libGL, libEGL, libdbus stand-in | inside | GPLv3 (this project; the window backends follow Cocotron's, MIT, and Darling's, GPLv3). Stubs have only names of functions, no code of Apple's. Some wrap a library of Darling's, which keeps its licence |
| Darling's constraint solver with a correction, and the Kiwi library in it (`scripts/build-layout.sh`) | inside, part of `libsafari_compat.dylib` | MIT (Cocotron); Kiwi BSD |
| Two shaders of WebGL after the ANGLE project's (`compat/webgl.m`) | inside, part of `libsafari_compat.dylib` | BSD |
| FreeType 2.14.1 | inside | FreeType licence (FTL) |
| fontconfig 2.16.0, libpng 1.6.50, libtiff 4.7.0, giflib 5.2.2, Brotli 1.1.0 | inside | MIT-like, each its own |
| libjpeg-turbo 2.1.5.1 | inside | IJG and BSD |
| libwebp 1.6.0, dav1d 1.5.3, libavif 1.3.0 with libyuv | inside, `libsow_codecs.dylib` | BSD, each its own |
| FFmpeg 8.0.1, with the files in `native/media` | inside, `usr/lib/native` | LGPL 2.1 or later; no GPL or non-free part is switched on. Its source and `build-ffmpeg.sh` must go with it. It has no H.264, HEVC or AAC decoder: those are Windows' own |
| LLVM 21.1.8, a part | `files\cider-llvm.dll` | Apache 2.0 with LLVM exceptions |
| HarfBuzz 15.2.0 | inside, `libsow_text.dylib` | MIT-like |
| Fonts: Inter, Liberation | inside | SIL Open Font Licence 1.1 |
| Fonts: DejaVu | inside | Bitstream Vera licence, free |
| Framework7 icons 5.0.5, as drawings for symbols | inside | MIT |
| Time zones (tzdata) | inside | public domain |
| zlib 1.3.1, liblzma 5.8.1, bzip2 1.0.8, lzfse 1.0 | in Cider Setup.exe | zlib; 0BSD; BSD-like; BSD (lzfse is a separate open-source release of Apple's, not part of the Safari download) |

An open question: ciderserver.exe
---------------------------------

**Not with certainty: by the usual reading of the GPL, no, unless Darling's authors allow it.** This is not legal advice.

- GPLv3 section 5(c): somebody who passes on a changed work "must license the entire work, as a whole, under this License".
- The Free Software Foundation, who wrote the GPL, says of APSL 2.0: "a free software license, incompatible with the GNU GPL"
  (gnu.org/licenses/license-list.html#apsl2, gnu.org/philosophy/apsl.html).
- The APSL is not the obstacle. Its section 4 allows a "Larger Work" with other code as a single product, if the APSL is kept for its part
  and the source of changes to it is published.
- ciderserver.exe links both into one program, so it is not a collection of separate programs, which the GPL would allow.
- Darling does the same and has had the question open since 2019: github.com/darlinghq/darling/issues/542. Its developers think that the GPL
  code may call APSL code; one of them also wrote that GPL libraries used by non-GPL ones, all given out together, are "certainly" an issue. There
  is no written exception in darlingserver, and most of the glue files in its `duct-tape/src` have no licence notice at all.
- Darling's own libraries have the same mix (GPL code in libsystem_kernel, used by APSL libraries), so the question is not only about this file.

What can be done:

1. **Ask Darling's authors** for an additional permission (GPLv3 section 7) to link their code with APSL code, and add the same to Cider's own
   code. This solves both cases and is the cleanest way. Contributions have many authors, so it may take time.
2. **Write the glue again** for Cider under a licence that fits (for example MIT or BSD), so that ciderserver.exe holds only that and APSL code.
   It is the smaller half of the server. The libraries in the archive keep the question.
3. **Do not give out the built program**, only its source, and let users build it. That needs a compiler, so it is no way for a plain PC.
4. Give it out as Darling does and accept the risk that an author objects.

**The fourth was chosen for the one release of Cider.** Whoever holds rights in this code and objects: please get in touch through euanh.com. Before you
give out a build of your own, decide for yourself.

Whatever is given out, the GPL (section 6) and the APSL (section 2.2) also ask for the source of exactly these versions: this repository with its build
scripts, darlingserver 3a74662d59e4, bootstrap_cmds 1e4960bc6d77 and the Darling repositories in the list.
