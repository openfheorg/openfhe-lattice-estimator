# syntax=docker/dockerfile:1.7
#
# openfhe-lattice-estimator
#
# Everything docs/getting-started.md lists under "Native install" is baked in
# here: SageMath, numpy/scipy, the lattice-estimator, and an OpenFHE built with
# WITH_NOISE_DEBUG.
#
# The base image is a plain apt-based Ubuntu 24.04 with Sage installed into a
# venv under /home/sage -- there is no conda involved, so OpenFHE, the estimator
# binaries and Sage all share one system libstdc++.
#
#   docker compose build
#   docker compose run --rm estimator \
#       sage -python scripts/paramsestimator/binfhe_params.py -t 3 -d 0 -p STD128Q -n 8
#
# To move to a newer OpenFHE, bump OPENFHE_REF (or pass --build-arg).

ARG SAGE_IMAGE=sagemath/sagemath:10.9

# ---------------------------------------------------------------------------
# Stage 1 -- build and install OpenFHE.
#
# Kept in its own stage so the ~2 GB source/object tree never reaches the final
# image, and so this (slow) layer is cached until OPENFHE_REF actually changes.
# ---------------------------------------------------------------------------
FROM ${SAGE_IMAGE} AS openfhe-base

USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG OPENFHE_REPO=https://github.com/openfheorg/openfhe-development.git
# The OpenFHE revision to build: a tag, branch or FULL 40-char commit sha
# (`git fetch <abbrev>` fails with "couldn't find remote ref"). It is also set
# twice in docker-compose.yml; docs/image-and-pins.md records each pin move.
ARG OPENFHE_REF=v1.6.2
ARG OPENFHE_PREFIX=/opt/openfhe
# Some OpenFHE translation units peak around 2 GB of RSS, so an unbounded
# -j$(nproc) will OOM a many-core machine. Default low; raise it explicitly.
ARG MAKE_JOBS=4
# clang-18 measured ~2x faster than gcc for BinFHE gates in our own A/B runs --
# but that was measured SINGLE-THREADED and before the current hybrid work, and
# the ordering is reported to flip multi-threaded (gcc ahead). So treat this
# default as a starting point, not a finding: build a gcc image with
#
#   docker build --build-arg CC_BIN=gcc --build-arg CXX_BIN=g++ ...
#
# gcc-13 is already present via build-essential, so nothing else changes. The
# DSE keeps cost cells per (thread mode, compiler) regime for this reason and
# refuses to rank on a regime it has not measured; see dse_model.COST_REGIMES.
ARG CC_BIN=clang-18
ARG CXX_BIN=clang++-18
# WARNING: ON compiles -march=native, so the image only runs on a CPU at least
# as capable as the one that BUILT it -- otherwise SIGILL. Set OFF to produce a
# portable image; keep ON when building on the machine you will measure on.
ARG WITH_NATIVEOPT=ON

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        clang-18 \
        gcc-14 \
        g++-14 \
        cmake \
        git \
        libomp-18-dev \
        libomp-dev \
    && rm -rf /var/lib/apt/lists/*

# init+fetch rather than `clone --branch`, which accepts only tags and branch
# names. This form also takes a full commit SHA, which is how a dev-branch head
# gets pinned. Submodules are required: OpenFHE vendors cereal.
RUN git init -q /tmp/openfhe \
    && git -C /tmp/openfhe remote add origin "${OPENFHE_REPO}" \
    && git -C /tmp/openfhe fetch --depth 1 origin "${OPENFHE_REF}" \
    && git -C /tmp/openfhe checkout -q --detach FETCH_HEAD \
    && git -C /tmp/openfhe submodule update --init --recursive --depth 1 \
    && git -C /tmp/openfhe log -1 --format="pinned OpenFHE: %H %d %s" \
    && git -C /tmp/openfhe log -1 --format="%H" >  /tmp/openfhe/.openfhe-ref \
    && git -C /tmp/openfhe log -1 --format="%s" >> /tmp/openfhe/.openfhe-ref
# The RESOLVED sha is written to a file (and carried into the final image below)
# because the line printed just above is only visible while this layer actually
# executes: a cached rebuild does not replay it, and neither does anyone who did
# not keep the build log. Without a record inside the image there is no way to
# ask "which OpenFHE am I actually linked against?", and two hazards go unseen.
#
#   1. A force-pushed sha KEEPS RESOLVING. GitHub serves it directly even once it
#      is no longer any branch tip, so the build never fails -- it happily keeps
#      describing superseded code. `git branch -r --contains <sha>` returning
#      nothing is the only tell, and nobody runs that.
#   2. Gate-cost cells are valid only for the commit they were measured on. With
#      the sha recorded, `dse.py doctor` compares the library it found against
#      the pin the active regime's cells carry and says so.
#
# Two lines: the sha, then the commit subject.

# WITH_NOISE_DEBUG=ON is the whole point of this build. Without it OpenFHE emits
# no per-bootstrap noise values, the scripts read an empty noise file, and they
# fail deep inside statistics.stdev() with an error that names no cause.
# ---------------------------------------------------------------------------
# Stage 1b -- build and install OpenFHE, once, at NATIVE_SIZE=64.
#
# There used to be a second build at NATIVE_SIZE=32, because BinFHE gates ran
# ~2x faster on 32-bit words and NATIVE_SIZE was a build-wide choice. Since
# OpenFHE 9e8045db a 64-bit build narrows each bootstrapping key to 32-bit
# internal forms by default whenever that key's moduli fit, so the 64-bit build
# now gets that speed on its own -- and a genuine NATIVE_SIZE=32 build is the
# WORSE measurement: the build system forces HAVE_INT128 off there, so it cannot
# use the lazy 128-bit inner product, and past six gadget digits it loses to the
# path a default caller gets. One library, one harness.
# ---------------------------------------------------------------------------
FROM openfhe-base AS openfhe-ns64
ARG MAKE_JOBS
ARG CC_BIN
ARG CXX_BIN
ARG WITH_NATIVEOPT
RUN cmake -S /tmp/openfhe -B /tmp/build64 \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_COMPILER="${CC_BIN}" \
        -DCMAKE_CXX_COMPILER="${CXX_BIN}" \
        -DCMAKE_INSTALL_PREFIX=/opt/openfhe \
        -DNATIVE_SIZE=64 \
        -DWITH_NOISE_DEBUG=ON \
        -DWITH_NATIVEOPT="${WITH_NATIVEOPT}" \
        -DBUILD_UNITTESTS=OFF \
        -DBUILD_EXAMPLES=OFF \
        -DBUILD_BENCHMARKS=OFF \
    && cmake --build /tmp/build64 --parallel "${MAKE_JOBS}" \
    && cmake --install /tmp/build64 \
    && rm -rf /tmp/build64

# ---------------------------------------------------------------------------
# Stage 2 -- the estimator image itself.
# ---------------------------------------------------------------------------
FROM ${SAGE_IMAGE} AS estimator

USER root
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

ARG OPENFHE_PREFIX=/opt/openfhe
ARG LATTICE_ESTIMATOR_REPO=https://github.com/malb/lattice-estimator.git
ARG LATTICE_ESTIMATOR_REF=53da5982597709ba0fdf94ea37a84d822310fd84
# uid:gid that owns /workspace and runs the container. The default matches the
# usual first-user id on Linux, so a bind-mounted repo stays writable.
ARG APP_UID=1000
ARG APP_GID=1000
ARG CC_BIN=clang-18
ARG CXX_BIN=clang++-18

# cmake/make/git are absent from the base image; the estimator's own two
# binaries are compiled here (and again at runtime if the repo is mounted over).
# Same toolchain as stage 1 on purpose: this project's CMakeLists adopts
# OpenFHE_CXX_FLAGS verbatim, which were recorded by that compiler.
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        ca-certificates \
        clang-18 \
        gcc-14 \
        g++-14 \
        cmake \
        git \
        libomp-18-dev \
        libomp-dev \
    && rm -rf /var/lib/apt/lists/*

COPY --from=openfhe-ns64 /opt/openfhe /opt/openfhe
# One SOURCE file rides along with the install: dse_shipfit reads OpenFHE's
# shipped parameter table straight from binfhecontext.cpp rather than
# transcribing 45 rows into Python (a transcription is how cyclOrder was once
# read as N). Without it dse_beats and the shipped-set controls fail on a fresh
# machine, which is exactly where they are needed. BINFHECONTEXT_SRC below points
# the scripts at it.
COPY --from=openfhe-base /tmp/openfhe/src/binfhe/lib/binfhecontext.cpp /opt/openfhe/share/openfhe-src/binfhecontext.cpp

# And the resolved commit of that OpenFHE, so the image can answer "which
# library is this?" without a build log. `dse.py doctor` reads it and compares it
# against the pin the active cost regime's cells were measured on.
COPY --from=openfhe-base /tmp/openfhe/.openfhe-ref /opt/openfhe/share/openfhe-src/OPENFHE_REF

# Register OpenFHE with the dynamic linker rather than exporting
# LD_LIBRARY_PATH, which would leak into every subprocess the scripts spawn.
RUN echo "/opt/openfhe/lib" > /etc/ld.so.conf.d/openfhe.conf && ldconfig

RUN git clone "${LATTICE_ESTIMATOR_REPO}" /opt/lattice-estimator \
    && git -C /opt/lattice-estimator checkout --detach "${LATTICE_ESTIMATOR_REF}" \
    && rm -rf /opt/lattice-estimator/.git

# Sage's tree ships as mode 0750 owned by the image's built-in `sage` user
# (uid 1001). Relaxing this one directory lets the container run under the
# host's uid instead, which is what keeps bind-mounted files writable.
RUN chmod 0755 /home/sage

# Deliberately NOT putting Sage's venv bin on PATH. Importing sage.all from a
# python that lacks Sage's own environment makes it retry its interface
# subprocesses (GAP, Singular, PARI) without bound -- a fork storm, not merely a
# slow import. Use `sage -python` for every script, including
# binfhe_params_validator.py: it imports binfhe_params_helper, which does
# `from estimator import *`. The plain `python3` form documented for a native
# install is fine on a host where apt's sagemath puts sagelib in the system
# python3, but this image keeps Sage in its own venv, so it does not apply here.
# CC/CXX so the runtime rebuild in docker/entrypoint.sh uses the same compiler
ENV CC=${CC_BIN} \
    CXX=${CXX_BIN} \
    PYTHONPATH=/opt/lattice-estimator \
    CMAKE_PREFIX_PATH=${OPENFHE_PREFIX} \
    OPENFHE_INSTALL_DIR=${OPENFHE_PREFIX} \
    HOME=/tmp \
    DOT_SAGE=/tmp/.sage \
    MPLCONFIGDIR=/tmp/.mpl \
    BINFHECONTEXT_SRC=/opt/openfhe/share/openfhe-src/binfhecontext.cpp \
    OPENFHE_REF_FILE=/opt/openfhe/share/openfhe-src/OPENFHE_REF

# The scripts resolve "build/bin" against the repository root (not the working
# directory), so that name is what they look for unless ESTIMATOR_BUILD_DIR says
# otherwise.
# Carried into the image so the entrypoint's runtime reconfigure (which happens
# whenever build/ is cleared, e.g. between regime measurements) uses the same
# toolchain the image was built with rather than cmake's default.
ENV ESTIMATOR_CC="${CC_BIN}" \
    ESTIMATOR_CXX="${CXX_BIN}"

WORKDIR /workspace
COPY . /workspace

# The harness must be built with the SAME compiler as OpenFHE. Without this
# flag cmake picked its default `cc` (gcc on Ubuntu) while OpenFHE was built
# with clang-18, so the image was a mixed toolchain and a ranking labelled
# "clang" was only half clang. The gate loop lives in OpenFHE, so the practical
# error was small -- but the DSE keys its cost cells by compiler, and a regime
# label has to mean what it says.
#
# CXX only: this project declares no C language and has no C source, so a
# -DCMAKE_C_COMPILER is unused and cmake warns that it is. The OpenFHE stages
# above do pass it, because OpenFHE's build does compile C.
RUN cmake -S /workspace -B /workspace/build -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_CXX_COMPILER="${CXX_BIN}" \
        -DCMAKE_PREFIX_PATH=/opt/openfhe -DCMAKE_BUILD_RPATH=/opt/openfhe/lib \
    && cmake --build /workspace/build --parallel "$(nproc)" \
    && chown -R ${APP_UID}:${APP_GID} /workspace

COPY docker/entrypoint.sh /usr/local/bin/estimator-entrypoint
RUN chmod 0755 /usr/local/bin/estimator-entrypoint

USER ${APP_UID}:${APP_GID}

ENTRYPOINT ["/usr/local/bin/estimator-entrypoint"]
CMD ["bash"]
