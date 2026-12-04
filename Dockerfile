# syntax=docker/dockerfile:1
#
# Multi-stage Dockerfile for ACL2 on SBCL.
#
# This file has three final build targets, selected with --target:
#
#   runtime    - Lean image: SBCL + ACL2 + books as source (not certified).
#                Built for linux/amd64 and linux/arm64 by the
#                multi-platform workflow in KestrelInstitute/acl2-docker-ci
#
#   kcerts     - Medium image: everything in 'runtime', plus the
#                STP and Z3 solvers, with all the books reachable from
#                kestrel/top certified.
#                Built for linux/amd64 and linux/arm64 by the
#                kcerts workflow in KestrelInstitute/acl2-docker-ci
#
#   allcerts   - Large image: everything in 'kcerts', plus the rest of the
#                books of the standard "make regression" suite certified,
#                the files Emacs's acl2-doc reads for the full manual, the
#                xdoc agent corpus, and the acl2-mcp server for agents.
#                Built for linux/amd64 and linux/arm64 by the
#                allcerts workflow in KestrelInstitute/acl2-docker-ci
#
# ('kcerts' builds on the intermediate 'cert-base' stage, which adds the
# solvers and a common certify-and-clean script, and 'allcerts' builds on
# 'kcerts': its regression skips the already-certified kestrel books and
# certifies the rest.  This layering means an allcerts build produces the
# kcerts image along the way, the two images share their
# kestrel layers, and the allcerts certification artifacts are split across
# two layers instead of one very large one.)
#
# IMPORTANT: 'allcerts' is the last stage in this file, so a plain
# "docker build ." with no --target builds the allcerts image, which runs a
# full book regression and can take hours.  For the lean image, build with:
#   docker build --target runtime .
#
# =============================================================================
# SBCL VERSION CONFIGURATION
# =============================================================================
# To update SBCL version, change BOTH of these values together.
# To compute SHA256: curl -fsSL "<url>" | shasum -a 256
#
ARG SBCL_VERSION=2.6.1
ARG SBCL_SHA256=5f2cd5bb7d3e6d9149a59c05acd8429b3be1849211769e5a37451d001e196d7f
# =============================================================================
#
# Other build arguments:
#   ACL2_COMMIT       - ACL2 commit/tag/branch to build (default: master)
#   ACL2_BUILD_TYPE   - "master" or "commit" (see acl2-builder stage)
#
# Build arguments used only by the 'kcerts' and 'allcerts' targets:
#   STP_VERSION       - STP release tag to build from source
#   MINISAT_COMMIT    - commit of STP's minisat fork (STP build dependency)
#   CMS_VERSION       - CryptoMiniSat release (STP's default SAT solver)
#   CADICAL_COMMIT, CADIBACK_COMMIT
#                     - commits of the CaDiCaL and CadiBack forks that
#                       CryptoMiniSat builds in
#   Z3_SOLVER_VERSION - version of the z3-solver PyPI package, which provides
#                       both the z3 executable and the Python bindings that
#                       Smtlink uses
#   CERT_JOBS         - parallel book certification jobs (default: nproc)
#   KCERTS_BOOKS, REGRESSION_BOOKS
#                     - for a QUICK TEST build only: books to certify in
#                       place of kestrel/top (kcerts stage) and in place of
#                       the full regression (allcerts stage), e.g.
#                       "kestrel/axe/stp-clause-processor" and
#                       "kestrel/axe/defthm-stp-tests".  The agent corpus
#                       and the acl2-doc files are then left out, since
#                       they are made from the manual, which only the full
#                       regression builds.  Default blank: kestrel/top and
#                       the full regression.  Never publish such an image
#                       as acl2-kcerts or acl2-allcerts.
#
# Build arguments used only by the 'allcerts' target:
#   ACL2_MCP_REPO     - the acl2-mcp repository to install the server from
#   ACL2_MCP_COMMIT   - the acl2-mcp commit (full hash) or branch to install
#                       (default: main; the allcerts workflow passes the
#                       commit that main is at, so the image's label
#                       records it)

# =============================================================================
# Stage 1: Build SBCL from source
# =============================================================================
FROM ubuntu:24.04 AS sbcl-builder

# Import ARGs and persist as ENV for use throughout this stage
ARG SBCL_VERSION
ARG SBCL_SHA256
ENV SBCL_VERSION=${SBCL_VERSION}
ENV SBCL_SHA256=${SBCL_SHA256}

# Install bootstrap SBCL from apt (works for both amd64 and arm64)
# plus build dependencies
# libzstd-dev is required for --fancy flag (zstd core compression)
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    curl \
    ca-certificates \
    zlib1g-dev \
    libzstd-dev \
    bzip2 \
    sbcl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

# Download SBCL source and verify checksum
# (If version and SHA256 don't match, this will fail)
RUN echo "Downloading SBCL ${SBCL_VERSION}..." && \
    curl -fsSL "https://downloads.sourceforge.net/project/sbcl/sbcl/${SBCL_VERSION}/sbcl-${SBCL_VERSION}-source.tar.bz2" \
    -o sbcl-source.tar.bz2 && \
    echo "Verifying SHA256: ${SBCL_SHA256}" && \
    echo "${SBCL_SHA256}  sbcl-source.tar.bz2" | sha256sum -c - && \
    tar xjf sbcl-source.tar.bz2 && \
    rm sbcl-source.tar.bz2

# Build SBCL with ACL2-recommended switches
# See ACL2 xdoc topic SBCL-INSTALLATION for details
# --fancy enables core compression (requires libzstd-dev) and other optional features
# --dynamic-space-size=4Gb is sufficient for building ACL2; users can increase at runtime
WORKDIR /build/sbcl-${SBCL_VERSION}
RUN sh make.sh \
      --without-immobile-space \
      --without-immobile-code \
      --without-compact-instance-header \
      --fancy \
      --dynamic-space-size=4Gb \
      --prefix=/usr/local

RUN sh install.sh

# =============================================================================
# Stage 2: Build ACL2
# =============================================================================
FROM ubuntu:24.04 AS acl2-builder

# Copy SBCL from builder
COPY --from=sbcl-builder /usr/local /usr/local

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    curl \
    git \
    libssl-dev \
    make \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /root

# ACL2 version arguments
# ACL2_COMMIT: The commit hash or ref to build (workflow passes full hash)
# ACL2_BUILD_TYPE: "master" or "commit" - controls git branch setup
#   - master: sets up local master branch with upstream tracking (git pull works)
#   - commit: leaves as detached HEAD (for non-master refs)
ARG ACL2_COMMIT=master
ARG ACL2_BUILD_TYPE=master

# Clone ACL2 with shallow history
# Git is included so users can update ACL2 inside the container.
RUN git init acl2 && \
    cd acl2 && \
    git remote add origin https://github.com/acl2/acl2.git && \
    git fetch --depth 1 origin ${ACL2_COMMIT} && \
    if [ "${ACL2_BUILD_TYPE}" = "master" ]; then \
      git update-ref refs/remotes/origin/master FETCH_HEAD && \
      git checkout -b master FETCH_HEAD && \
      git branch --set-upstream-to=origin/master master; \
    else \
      git checkout FETCH_HEAD; \
    fi

# --------------------------------------------------------------------------
# ALTERNATIVE: Zipball download (smaller image, no git required)
#
# Pros: ~75-125 MB smaller image, faster download
# Cons: No "git pull" capability, requires ACL2_SNAPSHOT_INFO for version banner
#
# To use zipball instead:
#   1. Remove `git` from apt-get install above, add `unzip`
#   2. Replace the git clone above with:
#        ARG ACL2_SNAPSHOT_INFO="Local Docker build from ACL2 ${ACL2_COMMIT}"
#        RUN curl -fsSL "https://api.github.com/repos/acl2/acl2/zipball/${ACL2_COMMIT}" -o acl2.zip \
#            && unzip -q acl2.zip \
#            && mv acl2-acl2-* acl2 \
#            && rm acl2.zip
#        ENV ACL2_SNAPSHOT_INFO=${ACL2_SNAPSHOT_INFO}
#   3. Remove `git` from runtime stage apt-get install
# --------------------------------------------------------------------------

WORKDIR /root/acl2

# Create SBCL wrapper script for building ACL2
# Use 4GB for build phase (GitHub runners have ~7GB RAM)
# Users can set higher values at runtime for full regressions (32GB recommended)
RUN echo '#!/bin/sh' > /usr/local/bin/sbcl-acl2 && \
    echo 'exec /usr/local/bin/sbcl --dynamic-space-size 4000 "$@"' >> /usr/local/bin/sbcl-acl2 && \
    chmod +x /usr/local/bin/sbcl-acl2

# Test that SBCL works before building
RUN /usr/local/bin/sbcl-acl2 --version

# Build ACL2 (show make.log on failure for debugging)
RUN make LISP=/usr/local/bin/sbcl-acl2 || (cat make.log && exit 1)

# Generate certdep files and detect ACL2 features.
# This is a lightweight alternative to "make basic" (which certifies books).
# Without this step, cert.pl fails with "Missing build/acl2-version.certdep".
# See books/build/features.sh for details on what this generates.
RUN cd books && make ACL2=/root/acl2/saved_acl2 build/Makefile-features

# Note: Books are NOT certified in this stage.
# The 'runtime' image ships them uncertified; the 'kcerts' and 'allcerts'
# stages below certify them (kestrel/top's dependency tree and the full
# regression suite, respectively).

# Gather SBCL and ACL2 under /stage so the runtime stage takes both in a
# single COPY (see there).  The sbcl-acl2 wrapper is only for the build above.
# Nothing in the ACL2 tree is left writable by group or others (the ACL2
# build makes its copies of the sources in saved/ writable by anyone), so a
# user other than root can read ACL2 and the books but not change them.
RUN mkdir -p /stage/usr /stage/root && \
    cp -a /usr/local /stage/usr/local && \
    rm /stage/usr/local/bin/sbcl-acl2 && \
    mv /root/acl2 /stage/root/acl2 && \
    chmod -R go-w /stage/root/acl2

# =============================================================================
# Stage 3: Common runtime environment (shared by all final targets)
# =============================================================================
FROM ubuntu:24.04 AS runtime-base

# OCI labels (additional labels added by workflow)
LABEL org.opencontainers.image.title="ACL2"
LABEL org.opencontainers.image.description="ACL2 theorem prover built on SBCL"
LABEL org.opencontainers.image.licenses="BSD-3-Clause"
LABEL org.opencontainers.image.url="https://www.cs.utexas.edu/~moore/acl2/"

# Runtime dependencies
# - build-essential: some books (e.g., quicklisp) compile C code during certification
# - git: allows "git pull" to update ACL2 inside the container
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    ca-certificates \
    git \
    libssl3 \
    make \
    perl \
    && rm -rf /var/lib/apt/lists/*

# Create read-only test file required by books/oslib/tests/copy certification
RUN touch /root/foo && chmod a-w /root/foo

# ACL2 environment setup
# - bin/ contains the 'acl2' launcher script
# - books/build/ contains cert.pl and other build tools
ENV ACL2_ROOT="/root/acl2"
ENV ACL2="${ACL2_ROOT}/saved_acl2"
ENV PATH="${ACL2_ROOT}/bin:${ACL2_ROOT}/books/build:${PATH}"

# USER is required by oslib::default-tempfile-aux
ENV USER="root"

WORKDIR /root/acl2

CMD ["acl2"]

# =============================================================================
# Stage 4: Lean runtime image (build target: runtime)
# =============================================================================
FROM runtime-base AS runtime

# Copy SBCL and ACL2 (/usr/local and /root/acl2) in one COPY.  SBCL runs
# saved_acl2.core only under the very SBCL build that saved it, and BuildKit
# reuses a cached layer when the instruction and its inputs' definitions
# match, without comparing file contents.  With separate COPYs from
# sbcl-builder and acl2-builder, a partly pruned build cache can rebuild SBCL
# for ACL2 while reusing an older SBCL here, and every book then fails with
# "core was built for runtime ... but this is ...".
COPY --from=acl2-builder /stage/ /

# The Lisp that ACL2 runs on, recorded in every image built from here.
ARG SBCL_VERSION
LABEL edu.kestrel.acl2.lisp="SBCL" \
      edu.kestrel.acl2.lisp-version="${SBCL_VERSION}"

# Fail here, not during certification, if SBCL cannot run the ACL2 core.
RUN echo '(good-bye)' | "${ACL2}" > /dev/null

# =============================================================================
# Stage 5: Build the STP solver from source (used via 'cert-base')
# =============================================================================
# STP is not packaged for Ubuntu, so we build it (and its SAT solvers) from
# source.  STP is used by the Axe toolkit (books/kestrel/axe); the books
# build system enables the STP-dependent books when 'stp --version' works
# (see books/build/features.sh).
#
# STP picks its default SAT solver when it is compiled: CryptoMiniSat if it
# was built with it, otherwise minisat.  Axe calls stp without a solver
# option, so it gets that default, and some Axe queries that CryptoMiniSat
# solves in seconds take minisat several minutes.  So we build CryptoMiniSat
# too, and configure STP with FORCE_CMS so that the build fails rather than
# quietly falling back to minisat.  (minisat is still a required STP
# dependency.)
FROM ubuntu:24.04 AS stp-builder

# STP release tag, and the commit of STP's minisat fork to build against.
# (The minisat fork has no releases, so we pin a known-good commit.)
ARG STP_VERSION=2.4.1
ARG MINISAT_COMMIT=14c78206cd12d1d36b7e042fa758747c135670a4

# CryptoMiniSat release, and the commits of the CaDiCaL and CadiBack forks it
# builds in.  The CryptoMiniSat release is the one STP's own
# scripts/deps/setup-cms.sh uses.  CryptoMiniSat would fetch the other two at
# whatever their default branches are at build time, so we pin them.
ARG CMS_VERSION=5.14.7
ARG CADICAL_COMMIT=818c9562f114b315a9246ced943b66b60b38e8fb
ARG CADIBACK_COMMIT=445ddc2f2b5e54421af64e0652c2eb8444175322

# (pkg-config: CryptoMiniSat finds GMP with it)
RUN apt-get update && apt-get install -y --no-install-recommends \
    bison \
    build-essential \
    ca-certificates \
    cmake \
    flex \
    git \
    libboost-program-options-dev \
    libgmp-dev \
    pkg-config \
    zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /build

# Build minisat (STP's fork).  Install both into this stage (so the STP build
# can find it) and into /stage (staging tree copied into the final image).
RUN git init minisat && \
    cd minisat && \
    git remote add origin https://github.com/stp/minisat && \
    git fetch --depth 1 origin ${MINISAT_COMMIT} && \
    git checkout FETCH_HEAD && \
    cmake -S . -B build -DCMAKE_BUILD_TYPE=Release && \
    cmake --build build -j"$(nproc)" && \
    cmake --install build && \
    DESTDIR=/stage cmake --install build

# Build CryptoMiniSat, as STP's setup-cms.sh does: a static library, which
# gets linked into libstp, so nothing from it goes into /stage.  It builds
# CaDiCaL and CadiBack itself (via CMake FetchContent); the
# FETCHCONTENT_SOURCE_DIR_* settings point that at our pinned checkouts, and
# FETCHCONTENT_FULLY_DISCONNECTED keeps it from downloading anything else.
RUN for dep in cadical:${CADICAL_COMMIT} cadiback:${CADIBACK_COMMIT}; do \
      name=${dep%%:*}; commit=${dep#*:}; \
      git init ${name} && \
      git -C ${name} remote add origin https://github.com/meelgroup/${name} && \
      git -C ${name} fetch --depth 1 origin ${commit} && \
      git -C ${name} checkout FETCH_HEAD || exit 1; \
    done && \
    git clone --depth 1 --branch release/v${CMS_VERSION} https://github.com/msoos/cryptominisat && \
    cd cryptominisat && \
    cmake -S . -B build \
      -DCMAKE_BUILD_TYPE=Release \
      -DENABLE_ASSERTIONS=OFF \
      -DBUILD_SHARED_LIBS=OFF \
      -DSTATIC_BINARY=OFF \
      -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
      -DFETCHCONTENT_SOURCE_DIR_CADICAL=/build/cadical \
      -DFETCHCONTENT_SOURCE_DIR_CADIBACK=/build/cadiback && \
    cmake --build build -j"$(nproc)" && \
    cmake --install build

# Build STP.
# - lib/extlib-abc is a required submodule.
# - STP_ALLOCATOR=system avoids needing the mimalloc submodule.
# - The Python interface is not needed (Axe invokes the stp executable).
# - FORCE_CMS: fail if CryptoMiniSat is not found (see above).
RUN git clone --depth 1 --branch ${STP_VERSION} https://github.com/stp/stp && \
    cd stp && \
    git submodule update --init --depth 1 lib/extlib-abc && \
    cmake -S . -B build \
      -DCMAKE_BUILD_TYPE=Release \
      -DENABLE_PYTHON_INTERFACE=OFF \
      -DSTP_ALLOCATOR=system \
      -DFORCE_CMS=ON && \
    cmake --build build -j"$(nproc)" && \
    cmake --install build && \
    DESTDIR=/stage cmake --install build && \
    ldconfig && \
    stp --version

# =============================================================================
# Stage 6: Common certification environment (shared by 'kcerts' and 'allcerts')
# =============================================================================
# Starts from the lean runtime image and adds:
#   - STP (for Axe) and Z3 (for Smtlink)
#   - a shared certify-books-and-clean script (used by both cert stages)
# No books are certified in this stage.
FROM runtime AS cert-base

# Use bash with pipefail so failures aren't masked by pipes (e.g. tee below).
# (SHELL is inherited by the 'kcerts' and 'allcerts' stages.)
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG Z3_SOLVER_VERSION=5.0.0.0

# - python3/python3-venv: for the Smtlink solver setup below
# - libboost-program-options1.83.0: runtime library needed by the stp
#   executable (its other library dependencies are either copied from
#   stp-builder below or already present via build-essential)
RUN apt-get update && apt-get install -y --no-install-recommends \
    libboost-program-options1.83.0 \
    python3 \
    python3-venv \
    && rm -rf /var/lib/apt/lists/*

# ---- STP (for Axe) ----
COPY --from=stp-builder /stage/usr/local/ /usr/local/
RUN ldconfig && stp --version

# ---- Z3 (for Smtlink) ----
# The z3-solver PyPI package provides the z3 executable AND the matching
# Python bindings in one place: /root/.venvs/smtlink/bin contains 'z3' and
# 'python'.  We append that directory to PATH so that:
#   - books/build/features.sh finds 'z3 --version' and enables the
#     Smtlink-dependent books (OS_HAS_SMTLINK), and
#   - it does not shadow the system python3.
RUN python3 -m venv /root/.venvs/smtlink && \
    /root/.venvs/smtlink/bin/pip install --no-cache-dir "z3-solver==${Z3_SOLVER_VERSION}"
ENV PATH="${PATH}:/root/.venvs/smtlink/bin"

# Each Smtlink reads its configuration file from $SMT_HOME, then $HOME, then
# its own book directory:
#   - Smtlink (books/projects/smtlink/config.lisp) reads smtlink-config,
#     whose smt-cmd is the Python that has the Z3 bindings;
#   - Smtlink 3 (books/workshops/2026/chen-greenstreet-seltzer/config.lisp)
#     reads smtlink3-config, whose smt-cmd is the z3 executable.
# We write both files in $HOME with absolute paths BEFORE certification, so
# these values are baked into the certified books and do not depend on PATH
# at proof time.
RUN printf 'smt-cmd=/root/.venvs/smtlink/bin/python\n' > /root/smtlink-config && \
    printf 'smt-cmd=/root/.venvs/smtlink/bin/z3\n' > /root/smtlink3-config

# Sanity-check both solvers exactly the way the books use them, BEFORE
# spending hours on the regression:
# - 'z3' on PATH is what books/build/features.sh looks for
# - the smt-cmd of each Smtlink configuration file must run; the Python one
#   must import the Z3 bindings (as in books/projects/smtlink/README.md)
# - teststp.bash is Axe's own end-to-end STP test; it must print "Valid."
RUN z3 --version && \
    "$(sed -n 's/^smt-cmd=//p' /root/smtlink3-config)" --version && \
    "$(sed -n 's/^smt-cmd=//p' /root/smtlink-config)" -c "import z3; print('z3 python bindings:', z3.get_version_string())" && \
    out="$(bash books/kestrel/axe/teststp.bash)" && \
    echo "$out" && \
    echo "$out" | grep -q 'Valid\.' && \
    rm -f books/kestrel/axe/teststp.out

# Shared certification driver, used by the 'kcerts' and 'allcerts' stages.
# It runs the given certification command from the books/ directory and, on
# success, removes the certification artifacts not needed by include-book.
# Notes:
# - Each cert stage runs this in a SINGLE RUN instruction: the cleanup must
#   happen in the same layer as the certification, because deleting files in
#   a later layer would not reduce image size.
# - What include-book needs: the .lisp sources, the .cert files, and the
#   compiled .fasl files.
# - .port files are KEPT even though include-book does not read them for
#   certified books: cert.pl loads the .port file of every included book
#   before certifying a book (see make_cert_help.pl, and the ";; no_port"
#   note in cert.pl), so certifying any NEW book on top of the ones in the
#   image -- including the allcerts stage certifying the non-kestrel books
#   on top of kcerts -- fails with missing-package errors without them.
#   They are small; the space win from deleting them is negligible anyway.
# - .acl2x files (two-pass certification) and @expansion.lsp files are
#   KEPT for the same kind of reason: they are targets/dependencies in
#   cert.pl's dependency graph, so if they are missing, any later cert.pl
#   run whose dependency tree touches a two-pass book spends time
#   regenerating them, even when nothing actually needs recertification.
# - .pcert0 files (provisional certification, cert_param pcert) are KEPT
#   for the same reason again: the generated Makefile has foo.cert depend
#   on foo.pcert1, which depends on foo.pcert0, and marks .pcert0 as
#   .PRECIOUS (make itself removes .pcert1, an .INTERMEDIATE), so with the
#   .pcert0 deleted the next "make regression" redoes the whole
#   pcertify/convert/complete chain -- i.e. recertifies the book --
#   although nothing changed.  Only their .out logs are removed.
# - .cert.out files of successful books were already removed during the run
#   by CERT_PL_RM_OUTFILES; failed books keep theirs, which is how the
#   failure report below identifies them.
# - Build information is recorded in /root/acl2-build-info before the
#   cleanup, adding to what earlier certification runs of the same image
#   recorded there:
#     cert-times.lsp  each certified book's start time and elapsed time,
#                     from the .time files that TIME_CERT makes cert.pl
#                     write (which are then deleted with the other
#                     artifacts)
#     Makefile-*.lsp  the dependency information of the run, as an
#                     S-expression: make regression's Makefile-deps.lsp,
#                     or what cert.pl writes for "--smakefile -o
#                     build/Makefile-<name>"
#     cert-runs.txt   one line per run: start and end time (UTC), command
#   It is small, and holds nothing about the build machine.  The workflows
#   copy it out of the image as a build artifact.
COPY <<'EOF' /usr/local/bin/certify-books-and-clean
#!/bin/bash
# Usage: certify-books-and-clean <certification command...>
# Runs the command from ${ACL2_ROOT}/books, records certification times and
# dependencies in /root/acl2-build-info, then cleans up (see Dockerfile).
# Strict: exits nonzero if the command fails, listing the failed books.
set -u -o pipefail

# Certification-time settings.  Exported here rather than as image ENV, so
# the published images give cert.pl its normal behavior:
export CERT_PL_RM_OUTFILES=1   # drop .cert.out of each book that certifies (failures keep theirs)
export CERT_PL_TERSE=1         # short Making/Built lines: keeps a full regression under
                               # BuildKit's 2 MiB per-step log limit (needs ACL2 from Sep 2026)
export TIME_CERT=1             # write foo.cert.time etc., for cert-times.lsp below

info=/root/acl2-build-info
mkdir -p "${info}"

cd "${ACL2_ROOT}/books"
start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
touch /tmp/certify.start
if "$@" 2>&1 | tee /tmp/certify.log ; then
  echo "Certification succeeded."
  echo "Recording certification times and dependencies in ${info}..."
  # One entry per .time file, merged with the entries of earlier runs.  The
  # .time file holds bash's "time" output for the ACL2 run that certified
  # the target, written when that run ended, so the file's modification time
  # is the end and the start is that minus the "real" time.
  python3 - "${info}/cert-times.lsp" <<'PY' || echo "WARNING: could not write ${info}/cert-times.lsp"
import os, re, sys

out = sys.argv[1]
targets = ('.cert', '.pcert0', '.pcert1', '.acl2x')
entry = re.compile(r'^\(?\("((?:[^"\\]|\\.)*)" (\d+) (\d+)\)')
real = re.compile(r'^real\s+(\d+)m(\d+(?:\.\d+)?)s', re.M)

times = {}
if os.path.exists(out):
    with open(out) as f:
        for line in f:
            m = entry.match(line.strip())
            if m:
                times[re.sub(r'\\(.)', r'\1', m.group(1))] = (int(m.group(2)), int(m.group(3)))
for d, _, files in os.walk('.'):
    for name in files:
        target = name[:-len('.time')]
        if not (name.endswith('.time') and target.endswith(targets)):
            continue
        path = os.path.join(d, name)
        with open(path, errors='replace') as f:
            m = real.search(f.read())
        if not m:
            print('warning: no "real" time in ' + path, file=sys.stderr)
            continue
        elapsed = round((int(m.group(1)) * 60 + float(m.group(2))) * 1000)
        end = os.stat(path).st_mtime_ns // 1000000
        times[os.path.normpath(os.path.join(d, target))] = (end - elapsed, elapsed)

rows = sorted(times.items(), key=lambda kv: (kv[1][0], kv[0]))
with open(out, 'w') as f:
    f.write(
        '; Certification times of the books certified when this image was built.\n'
        '; Each entry is (TARGET START ELAPSED): TARGET is a certification target\n'
        '; (a .cert file, or a .pcert0, .pcert1 or .acl2x file) relative to the\n'
        '; books directory; START is when its certification began, in milliseconds\n'
        '; since 1970-01-01 UTC; ELAPSED is how long it took (wall clock), in\n'
        '; milliseconds.  Sorted by START.\n')
    if not rows:
        f.write('()\n')
    for i, (t, (s, e)) in enumerate(rows):
        t = t.replace('\\', '\\\\').replace('"', '\\"')
        f.write(('(' if i == 0 else ' ') + '("%s" %d %d)' % (t, s, e)
                + (')' if i == len(rows) - 1 else '') + '\n')
print('%d entries in %s' % (len(rows), out))
PY
  find build -maxdepth 1 -name 'Makefile-*.lsp' -newer /tmp/certify.start \
       -exec cp {} "${info}/" \;
  printf '%s  %s  %s\n' "${start}" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "${info}/cert-runs.txt"
  ls -l "${info}"
  echo "Removing certification artifacts not needed by include-book..."
  find . -type f \( -name '*.cert.out' -o -name '*.acl2x.out' \
       -o -name '*.pcert0.out' -o -name '*.pcert1.out' \
       -o -name '*.cert.time' -o -name '*.acl2x.time' \
       -o -name '*.pcert0.time' -o -name '*.pcert1.time' \
       -o -name 'workxxx*' \) -delete
  # The manual build (doc/top, allcerts only) also creates
  # doc/manual/download/: website-distribution archives of the manual
  # directory that sits right next to them.  Worse, since this image lacks
  # the 'zip' binary, xdoc/fancy/zip.sh (set -e) dies at its zip step,
  # AFTER creating its staging copy download/manual/ and BEFORE its
  # cleanup 'rm -rf manual' -- stranding a full extra copy of the manual
  # (~541 MB total observed).  None of it is useful inside the image.
  rm -rf doc/manual/download
  rm -f /tmp/certify.log /tmp/certify.start
  echo "Final books directory size:"
  du -sh .
else
  echo "=============================================================="
  echo "CERTIFICATION FAILED.  Books whose certification failed"
  echo "(each kept its .cert.out file; see the log above for details,"
  echo "or search it for 'CERTIFICATION FAILED'):"
  find . -name '*.cert.out' | sort
  echo "=============================================================="
  exit 1
fi
EOF
RUN chmod +x /usr/local/bin/certify-books-and-clean

# =============================================================================
# Stage 7: Kcerts image (build target: kcerts)
# =============================================================================
# Certifies kestrel/top and every book it depends on, using cert.pl.
# --keep-going: one broken book doesn't hide the others; cert.pl still exits
# nonzero at the end if anything failed, which fails this build (strict mode:
# no image is produced).  (A quick test build certifies KCERTS_BOOKS instead
# of kestrel/top; see the header.)
FROM cert-base AS kcerts

LABEL org.opencontainers.image.title="ACL2 (kestrel books certified)"
LABEL org.opencontainers.image.description="ACL2 theorem prover built on SBCL, with the books reachable from kestrel/top certified and the STP and Z3 solvers included"

ARG CERT_JOBS=
ARG KCERTS_BOOKS=

RUN J="${CERT_JOBS:-$(nproc)}" && \
    if [ -z "${KCERTS_BOOKS}" ]; then \
      echo "Certifying kestrel/top and its dependencies with -j${J}..."; \
    else \
      echo "QUICK TEST BUILD: certifying only ${KCERTS_BOOKS} with -j${J}..."; \
    fi && \
    certify-books-and-clean cert.pl -j "${J}" --keep-going \
      --smakefile -o build/Makefile-kcerts ${KCERTS_BOOKS:-kestrel/top}

# =============================================================================
# Stage 8: Allcerts image (build target: allcerts)
# =============================================================================
# Certifies all books in the standard "make regression" suite: all books
# except a small SLOW_BOOKS list (see books/GNUmakefile).  The regression
# runs with -k (keep going), so one broken book doesn't hide the others;
# make exits nonzero at the end if anything failed, which fails this build
# (strict mode: no image is produced).
#
# ACL2_DOC_GENERATE_SUPPORTING_FILES=t makes doc/top, which builds the
# manual, also write the files Emacs's acl2-doc reads for the full manual
# (books/system/doc/rendered-doc-combined.lsp and acl2-doc-search, about
# 440 MB), as "make regression-everything" does.
#
# This stage builds on 'kcerts', so the kestrel books are already certified
# (make's up-to-dateness checks skip them; their .cert and .port files are
# intact -- cert.pl needs the .port files of included books when certifying
# new books on top) and the regression certifies only the remaining books.  Building this target therefore builds
# the kcerts stage first; on a runner that has already built kcerts for the
# same ACL2 commit and build args, those layers come from the Docker cache.
FROM kcerts AS allcerts

LABEL org.opencontainers.image.title="ACL2 (all regression books certified)"
LABEL org.opencontainers.image.description="ACL2 theorem prover built on SBCL, with all regression books certified and the STP and Z3 solvers included"

# Build order only, to limit memory use.  make reads this file after
# books/GNUmakefile (a second -f), for the regression below only.  The
# prerequisites are order-only ('|'): no certificate depends on another
# because of these rules.
# - doc/top, which builds the manual and needs about 15 GB at its peak,
#   waits until every other book of the regression is certified, so that
#   it runs alone at the end.  The kcerts stage has already certified most
#   of the books doc/top includes, so without this rule doc/top starts
#   while much of the regression is still running, and on a machine with
#   24 GB of memory the out-of-memory killer stopped it.  The rule uses
#   books/GNUmakefile's own definition of the regression, which is why
#   make reads this file after GNUmakefile.  (No book depends on doc/top,
#   so it can wait for all of them.)
# - The two largest kestrel/axe/x86 books (about 7.5 and 6 GB) become
#   ready at almost the same time, along with the ndsu run-tests books of
#   the same library; this makes one wait for the other, so that they do
#   not run together (as in Dockerfile.allcerts-with-java).
COPY <<'EOF' /usr/local/share/acl2-allcerts-order.mk
# Read by make after books/GNUmakefile; see the Dockerfile's allcerts stage.
doc/top.cert: | $(filter-out doc/top.cert,$(filter-out $(SLOW_BOOKS),$(OK_CERTS)))
kestrel/axe/x86/unroller-code-only.cert: | kestrel/axe/x86/tester-code-only.cert
EOF

ARG CERT_JOBS=
ARG REGRESSION_BOOKS=

# The regression; or, in a quick test build (see the header), the same make
# command with the .cert files of REGRESSION_BOOKS as its goals.
RUN J="${CERT_JOBS:-$(nproc)}" && \
    if [ -z "${REGRESSION_BOOKS}" ]; then \
      echo "Certifying the full regression suite with -j${J}..." && \
      goals=regression; \
    else \
      echo "QUICK TEST BUILD: certifying only ${REGRESSION_BOOKS} with -j${J}..." && \
      goals="$(for b in ${REGRESSION_BOOKS}; do b="${b%.cert}"; echo "${b%.lisp}.cert"; done)"; \
    fi && \
    certify-books-and-clean make -k -j"${J}" \
      -f GNUmakefile -f /usr/local/share/acl2-allcerts-order.mk \
      ${goals} ACL2="${ACL2}" ACL2_DOC_GENERATE_SUPPORTING_FILES=t

# ---- Agent documentation corpus ----
# Convert the built manual (a byproduct of certifying doc/top above) into
# the agent-friendly corpus: one markdown-flavored text file per xdoc
# topic, plus a grep-able index.  See tools/DESIGN.md and tools/PLAN.md.
# This is a separate (cacheable) RUN: it only adds files, so same-layer
# placement with the regression is not needed.  ~90 s, ~0.4 GB.  Not in a
# quick test build, which has no manual to make it from.
# (.dockerignore admits exactly this one file into the build context.)
COPY tools/xdoc_extract.py /usr/local/bin/xdoc_extract.py
RUN if [ -z "${REGRESSION_BOOKS}" ]; then \
      python3 /usr/local/bin/xdoc_extract.py books/doc/manual books/doc/agent-corpus && \
      ls -la books/doc/agent-corpus && du -sh books/doc/agent-corpus; \
    else \
      echo "QUICK TEST BUILD: no agent corpus."; \
    fi

# ---- acl2-mcp ----
# The MCP server for ACL2 (https://github.com/bendyarm/acl2-mcp), at
# ACL2_MCP_COMMIT, so that one image holds ACL2, the certified books, the
# corpus and the server, pinned together.  These are the last layers, so a
# new acl2-mcp commit rebuilds only them.
#   /opt/acl2-mcp            the acl2-mcp sources at that commit, without
#                            git history; for-agents/.claude/skills holds
#                            the skills for agents that use the server
#   /opt/acl2-mcp/COMMIT     the commit's full hash
#   /opt/acl2-mcp/venv       its Python virtual environment
#   /opt/acl2-mcp/venv-freeze.txt
#                            the versions of the packages in the venv
#   /usr/local/bin/acl2-mcp  a link to the server, which puts it on PATH
#                            without the venv's python shadowing python3
# Everything belongs to root and is not writable by others, so the server
# runs as any user, also with a read-only root file system (see INSTALL.md
# for the docker run command).  The last command checks that the server
# starts and answers an MCP initialize request on its stdout.
ARG ACL2_MCP_REPO=https://github.com/bendyarm/acl2-mcp
ARG ACL2_MCP_COMMIT=main
RUN git init -q /opt/acl2-mcp && \
    git -C /opt/acl2-mcp fetch -q --depth 1 "${ACL2_MCP_REPO}" "${ACL2_MCP_COMMIT}" && \
    git -C /opt/acl2-mcp checkout -q FETCH_HEAD && \
    git -C /opt/acl2-mcp rev-parse HEAD > /opt/acl2-mcp/COMMIT && \
    rm -rf /opt/acl2-mcp/.git && \
    python3 -m venv /opt/acl2-mcp/venv && \
    /opt/acl2-mcp/venv/bin/pip install --no-cache-dir --quiet /opt/acl2-mcp && \
    rm -rf /opt/acl2-mcp/build /opt/acl2-mcp/*.egg-info && \
    /opt/acl2-mcp/venv/bin/pip freeze > /opt/acl2-mcp/venv-freeze.txt && \
    ln -s /opt/acl2-mcp/venv/bin/acl2-mcp /usr/local/bin/acl2-mcp && \
    ls /opt/acl2-mcp/for-agents/.claude/skills && \
    printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"docker-build","version":"1"}}}' \
      | timeout 120 acl2-mcp | grep '"serverInfo"'

LABEL edu.kestrel.acl2-mcp.revision="${ACL2_MCP_COMMIT}"

# Image defaults, for ACL2 sessions that start the same way every time: no
# ACL2 customization file (not even one in the working directory), and a
# UTF-8 locale.
ENV ACL2_CUSTOMIZATION=NONE \
    LANG=C.UTF-8
