# Agent image for the pipelines: OpenCode, Claude Code and Antigravity CLI (agy), gh, JDK, Maven, Python 3.13 + uv, Go, language servers,
# skaffold and kubectl.
# One image for every repository the factory works on (Java/Maven, Python, Go, Node).
# Built and pushed to ghcr.io/majowka/factory-agent by .github/workflows/agent-image.yml.

# Go: the minor version of Majowka/mesh-manager bridge-go/go.mod; the newest patch comes with every build.
# A go.mod that needs a newer Go downloads that toolchain itself (GOTOOLCHAIN=auto).
ARG GO_VERSION=1.27
ARG UV_VERSION=0.11.32
FROM docker.io/library/golang:${GO_VERSION} AS go
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM registry.access.redhat.com/ubi9/nodejs-22

USER 0

# gcc and glibc-devel: cgo for `go test -race` (verify of Majowka/mesh-manager bridge-go)
# util-linux-core: setsid, every engine call runs in a session of its own (agent-run.sh, proc-sweep.sh)
# diffutils (diff, cmp) and file: used by agents in runs (transcripts 14-16.12: "command not found")
RUN dnf install -y git jq tar gzip gcc glibc-devel util-linux-core diffutils file \
    && dnf clean all \
    && command -v setsid diff cmp file

# Both agent engines; agent-run.sh (ConfigMap agent-config) picks one per task
# Pinned, so an image rebuild does not change the engine (stable A/B measurements); bump on purpose.
ARG OPENCODE_VERSION=1.19.6
ARG CLAUDE_CODE_VERSION=2.1.333
# In the same layer: drop the npm cache and the per-platform OpenCode packages (x64, baseline, musl: four binaries of
# ~215 MB each). The baseline one stays as bin/opencode.exe: the kamil-poc nodes (x86-64-v2) have no AVX2, and
# postinstall would choose by the CPU of the build runner.
RUN npm install -g "opencode-ai@${OPENCODE_VERSION}" "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" \
    && ln -f "$(npm root -g)"/opencode-ai/node_modules/opencode-linux-x64-baseline/bin/opencode "$(npm root -g)"/opencode-ai/bin/opencode.exe \
    && rm -rf "$(npm root -g)"/opencode-ai/node_modules/opencode-* \
    && npm cache clean --force \
    && opencode --version && claude --version

# Antigravity CLI (agy), Google's agent for Google AI Pro accounts (successor of Gemini CLI for them), in /usr/local/bin.
# agy keeps its login in a file in a pod (no keyring there); agent-run.sh unpacks it from the secret antigravity-auth.
RUN curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/agy-install.sh \
    && HOME=/tmp/agy-home bash /tmp/agy-install.sh \
    && install -m 0755 /tmp/agy-home/.local/bin/agy /usr/local/bin/agy \
    && rm -rf /tmp/agy-install.sh /tmp/agy-home \
    && agy --version

# GitHub CLI z oficjalnego archiwum
ARG GH_VERSION=2.83.2
RUN curl -fsSL \
    "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_amd64.tar.gz" \
    -o /tmp/gh.tar.gz \
    && tar -xzf /tmp/gh.tar.gz -C /tmp \
    && cp /tmp/gh_${GH_VERSION}_linux_amd64/bin/gh /usr/local/bin/gh \
    && rm -rf /tmp/gh*

# ripgrep (rg) z oficjalnego archiwum; agenci OpenCode wołają rg
ARG RIPGREP_VERSION=15.1.0
RUN curl -fsSL \
    "https://github.com/BurntSushi/ripgrep/releases/download/${RIPGREP_VERSION}/ripgrep-${RIPGREP_VERSION}-x86_64-unknown-linux-musl.tar.gz" \
    | tar -xz -C /usr/local/bin --strip-components=1 "ripgrep-${RIPGREP_VERSION}-x86_64-unknown-linux-musl/rg" \
    && rg --version

# Skaffold (build i deployment aplikacji na Kubernetes)
ARG SKAFFOLD_VERSION=2.25.0
RUN curl -fsSL \
    "https://storage.googleapis.com/skaffold/releases/v${SKAFFOLD_VERSION}/skaffold-linux-amd64" \
    -o /usr/local/bin/skaffold \
    && chmod +x /usr/local/bin/skaffold

# kubectl (z niego korzysta skaffold przy deploymencie)
ARG KUBECTL_VERSION=1.37.2
RUN curl -fsSL \
    "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl \
    && chmod +x /usr/local/bin/kubectl

# OpenJDK 25 (Eclipse Temurin)
RUN mkdir -p /opt/java \
    && curl -fsSL \
    "https://api.adoptium.net/v3/binary/latest/25/ga/linux/x64/jdk/hotspot/normal/eclipse" \
    | tar -xz -C /opt/java --strip-components=1
ENV JAVA_HOME=/opt/java

# Maven z Maven Central
ARG MAVEN_VERSION=3.9.11
RUN mkdir -p /opt/maven \
    && curl -fsSL \
    "https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/${MAVEN_VERSION}/apache-maven-${MAVEN_VERSION}-bin.tar.gz" \
    | tar -xz -C /opt/maven --strip-components=1
ENV MAVEN_HOME=/opt/maven
ENV PATH="${JAVA_HOME}/bin:${MAVEN_HOME}/bin:${PATH}"

# Go
COPY --from=go /usr/local/go /usr/local/go
ENV GOTOOLCHAIN=auto
ENV PATH="/usr/local/go/bin:${PATH}"

# golangci-lint, the version Majowka/mesh-manager pins in .github/workflows/bridge-go.yml (verify gate `go`)
ARG GOLANGCI_LINT_VERSION=2.15.0
RUN curl -fsSL \
    "https://github.com/golangci/golangci-lint/releases/download/v${GOLANGCI_LINT_VERSION}/golangci-lint-${GOLANGCI_LINT_VERSION}-linux-amd64.tar.gz" \
    | tar -xz -C /usr/local/bin --strip-components=1 "golangci-lint-${GOLANGCI_LINT_VERSION}-linux-amd64/golangci-lint" \
    && golangci-lint version

# uv and Python 3.13 (python-build-standalone). python, python3 and python3.13 in /usr/local/bin point to it;
# dnf keeps using the system /usr/bin/python3. Caches (uv, pip, Go) go to $HOME, which the tasks set to the workspace.
COPY --from=uv /uv /uvx /usr/local/bin/
ARG PYTHON_VERSION=3.13
ENV UV_PYTHON_INSTALL_DIR=/opt/uv/python \
    UV_PYTHON_BIN_DIR=/usr/local/bin \
    UV_PYTHON_PREFERENCE=only-managed \
    UV_LINK_MODE=copy
RUN uv python install "${PYTHON_VERSION}" --default \
    && chmod -R a+rX /opt/uv \
    && python3 --version && uv --version && go version

# Language servers, so OpenCode's lsp tool can jump to definitions and references instead of grepping:
# pyright (Python), gopls (Go), typescript-language-server (TS/JS; uses the tsserver from the project's node_modules).
# OpenCode finds them on PATH; downloads at run time are off (OPENCODE_DISABLE_LSP_DOWNLOAD).
ARG PYRIGHT_VERSION=1.1.414
ARG TS_LANGUAGE_SERVER_VERSION=6.1.0
ARG GOPLS_VERSION=0.24.0
# typescript: the fallback tsserver of typescript-language-server when the checkout has no node_modules (self-review worktree)
ARG TYPESCRIPT_VERSION=5.9.3
RUN npm install -g "pyright@${PYRIGHT_VERSION}" "typescript-language-server@${TS_LANGUAGE_SERVER_VERSION}" "typescript@${TYPESCRIPT_VERSION}" \
    && npm cache clean --force \
    && GOBIN=/usr/local/bin GOPATH=/tmp/gopath GOCACHE=/tmp/gocache go install "golang.org/x/tools/gopls@v${GOPLS_VERSION}" \
    && rm -rf /tmp/gopath /tmp/gocache \
    && command -v pyright-langserver && gopls version && typescript-language-server --version
# OpenCode's built-in typescript server only starts when `typescript` resolves from the project's node_modules (the checkout of a plan / implement
# task has none, mesh-manager keeps it in frontend/): 188 lsp calls on mm 14-16.12 = 139 "No LSP server available" + 49 empty. opencode.json overrides it with
# typescript-language-server and this tsserver (a stable path: the global npm root differs per base image).
RUN mkdir -p /opt/factory && ln -sfn "$(npm root -g)/typescript" /opt/factory/typescript && test -f /opt/factory/typescript/lib/tsserver.js
ENV OPENCODE_EXPERIMENTAL_LSP_TOOL=true \
    OPENCODE_DISABLE_LSP_DOWNLOAD=true

# PyYAML for the loader of .factory/factory.yaml (pinned; the uv-managed Python is not a venv)
ARG PYYAML_VERSION=6.0.3
ARG JSONSCHEMA_VERSION=4.26.0
RUN uv pip install --python "$(command -v python3)" --system --break-system-packages --no-cache "pyyaml==${PYYAML_VERSION}" "jsonschema==${JSONSCHEMA_VERSION}" \
    && chmod -R a+rX /opt/uv && python3 -c 'import yaml, jsonschema; print("PyYAML", yaml.__version__, "jsonschema", jsonschema.__version__)'

# approve-gate of the PR reviewer (classes of a pull request, approve checks, advice comment): in the image, which gitops pins by
# digest, so neither a pull request nor an edit of agent-config changes what decides an approval
COPY approve-gate/approve_gate.py /opt/factory/approve_gate.py
RUN chmod 0555 /opt/factory/approve_gate.py && python3 -m py_compile /opt/factory/approve_gate.py \
    && rm -rf /opt/factory/__pycache__

# Loader of the per-repository configuration .factory/factory.yaml (pillar 2): in the image for the same reason, it holds
# the operator's limits that a repository cannot go past
COPY factory-config/factory_config.py factory-config/factory.schema.json /opt/factory/
RUN chmod 0555 /opt/factory/factory_config.py && chmod 0444 /opt/factory/factory.schema.json && python3 -m py_compile /opt/factory/factory_config.py \
    && rm -rf /opt/factory/__pycache__ && python3 /opt/factory/factory_config.py --help >/dev/null

# Skills of the factory (packs/<pack>/<skill>/SKILL.md), installed for both engines by agent-home.sh: in the image, so their
# version is the digest that gitops pins and no run pulls them from outside
COPY skills/packs /opt/factory/skills
RUN chmod -R a+rX,go-w /opt/factory/skills && test -f /opt/factory/skills/core/review-triage/SKILL.md

# LSP plugins for Claude Code (manifests only: the servers are the gopls, pyright and typescript-language-server above): in the
# image, so no run installs anything and HOME (empty in every run) holds no plugin; run_claude loads them with --plugin-dir
COPY lsp-plugins /opt/factory/lsp-plugins
RUN chmod -R a+rX,go-w /opt/factory/lsp-plugins && for f in /opt/factory/lsp-plugins/*/.claude-plugin/plugin.json; do python3 -m json.tool "$f" >/dev/null; done

USER 1001
