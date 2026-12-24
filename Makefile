# The dist release, as make targets. The scheduled workflow
# (.github/workflows/dist-release.yml) only checks out and calls `make release`;
# the manual procedure in README.md calls the same targets, so a run by hand and
# a run by the workflow do the same things in the same order.
#
#   make release-dry   everything up to and including the loadability check:
#                      generate, check, and stop. Nothing is committed, pushed
#                      or released.
#   make release       the same, then publish: a draft release holding the new
#                      tarballs, the docs commit pushed to master, the release
#                      published on that commit, every published asset checked.
#
# The order of the last steps is the safety: a release cannot be deleted (later
# dist versions point into it), so every step that can fail runs before it is
# public. A failure while generating or checking leaves nothing behind; a
# failure after the draft leaves a draft, which can be deleted; the release is
# published last.
#
# A dist version is published once: any tag or release named dist-<version> for
# today's date (JST) ends the run with "no release", and a "-2" name is never
# made.
#
# The recipes use bash (process substitution, pipefail-free sets).
SHELL := /bin/bash
.NOTPARALLEL:

# Variables (override on the command line):
#   VERSION       the version to build, today's date in JST by default
#   DOTCL SBCL    the Lisp commands
#   GH GIT        the gh and git commands (a test points them at stubs)
#   PUSH          the command that pushes the docs commit
#   RELEASE_DIR   working files of a run (default build/release; build/ is
#                 ignored by git)
#   READ_DEPS_DIR where the systems the .asd files need to be read are fetched
#   SETUP         "auto" installs missing tools on a CI runner and only checks
#                 elsewhere; "skip" does neither

VERSION      ?= $(shell TZ=Asia/Tokyo date +%F)
DOTCL        ?= dotcl
SBCL         ?= sbcl
GH           ?= gh
GIT          ?= git
PUSH         ?= $(GIT) push origin HEAD:master
RELEASE_DIR  ?= build/release
READ_DEPS_DIR ?= $(RELEASE_DIR)/read-deps
SETUP        ?= auto
REPO         ?= $(or $(GITHUB_REPOSITORY),$(shell $(GIT) remote get-url origin 2>/dev/null | sed -e 's|.*github.com[:/]||' -e 's|\.git$$||'))

# Where a step's note for the reader goes: the job summary on GitHub, nowhere else.
SUMMARY = "$${GITHUB_STEP_SUMMARY:-/dev/null}"

.PHONY: release release-dry release-decide release-setup release-validate \
        release-read-deps release-generate release-check-loadable \
        release-draft release-push-docs release-publish release-check-assets \
        release-prepare release-publish-all

# ---- the two entry points -------------------------------------------------

release:
	@$(MAKE) release-decide
	@if [ -s $(RELEASE_DIR)/skip ]; then \
	  echo "no release - $$(cat $(RELEASE_DIR)/skip)"; \
	  echo "no release - $$(cat $(RELEASE_DIR)/skip)" >> $(SUMMARY); \
	else \
	  $(MAKE) release-prepare && $(MAKE) release-publish-all; \
	fi

release-dry:
	@$(MAKE) release-decide
	@if [ -s $(RELEASE_DIR)/skip ]; then \
	  echo "no release - $$(cat $(RELEASE_DIR)/skip)"; \
	  echo "no release - $$(cat $(RELEASE_DIR)/skip)" >> $(SUMMARY); \
	else \
	  $(MAKE) release-prepare && \
	  echo "dry run: generated and checked $$(cat $(RELEASE_DIR)/version); nothing committed, pushed or released" | tee -a $(SUMMARY); \
	fi

# Everything that cannot publish anything.
release-prepare: release-setup release-validate release-read-deps release-generate release-check-loadable

# Everything that publishes, in the order that keeps a failure from being public.
release-publish-all: release-draft release-push-docs release-publish release-check-assets

# ---- the steps -------------------------------------------------------------

# Decide whether there is something to release. Writes $(RELEASE_DIR)/version
# and $(RELEASE_DIR)/skip (the reason, or empty).
release-decide:
	@set -eu; mkdir -p $(RELEASE_DIR); \
	version='$(VERSION)'; \
	echo "$$version" > $(RELEASE_DIR)/version; : > $(RELEASE_DIR)/skip; \
	last_tag=$$($(GIT) tag --list 'dist-*' --sort=-creatordate | head -1); \
	head_commit=$$($(GIT) rev-parse HEAD); \
	last_commit=; if [ -n "$$last_tag" ]; then last_commit=$$($(GIT) rev-list -n1 "$$last_tag"); fi; \
	if [ -n "$$last_commit" ] && [ "$$head_commit" = "$$last_commit" ]; then \
	  echo "master is the last release commit ($$last_tag)" > $(RELEASE_DIR)/skip; \
	elif $(GIT) tag --list "dist-$$version*" | grep -q .; then \
	  echo "a tag for $$version exists" > $(RELEASE_DIR)/skip; \
	elif $(GH) api "repos/$(REPO)/releases?per_page=100" --jq '.[].tag_name' | grep -q "^dist-$$version"; then \
	  echo "a release for $$version exists" > $(RELEASE_DIR)/skip; \
	fi; \
	echo "version $$version, last tag $${last_tag:-none}, skip: '$$(cat $(RELEASE_DIR)/skip)'"

# SBCL (validation), dotcl (generation and the loadability check) and the
# toolchain cffi-libffi needs. On a CI runner they are installed; elsewhere they
# only have to be there.
release-setup:
	@set -eu; \
	case "$(SETUP)" in \
	  skip) exit 0 ;; \
	  auto) if [ -n "$${CI:-}" ]; then \
	          sudo apt-get update && sudo apt-get install -y sbcl build-essential pkg-config libffi-dev; \
	          dotnet --version; \
	          dotnet tool install --global dotcl; \
	          if [ -n "$${GITHUB_PATH:-}" ]; then echo "$$HOME/.dotnet/tools" >> "$$GITHUB_PATH"; fi; \
	          export PATH="$$HOME/.dotnet/tools:$$PATH"; \
	        fi ;; \
	esac; \
	for c in "$(SBCL)" "$(DOTCL)" "$(GIT)" "$(GH)" jq; do \
	  command -v "$$c" >/dev/null 2>&1 || { echo "missing tool: $$c" >&2; exit 1; }; \
	done

# Schema, upstream state and the source ledger.
release-validate:
	$(SBCL) --script scripts/validate.lisp
	LEDGER_CHECK_NETWORK=1 $(SBCL) --script scripts/validate.lisp
	$(SBCL) --script scripts/test-source-ledger.lisp

# The systems the .asd files need to be read (scripts/read-deps.txt; not shipped, see README).
release-read-deps:
	@set -eu; rm -rf $(READ_DEPS_DIR); mkdir -p $(RELEASE_DIR); \
	scripts/fetch-read-deps.sh $(READ_DEPS_DIR)

# Generate the dist, and refuse a result a person should look at first: a .asd
# file that could not be read (its systems would be missing), or a system that
# disappeared since the previous version. Only the names are compared (project,
# system file, system): a line also lists the dependencies, and a system whose
# dependencies changed has not disappeared.
release-generate:
	@set -eu; V=$$(cat $(RELEASE_DIR)/version); \
	CL_SOURCE_REGISTRY="$$(cd $(READ_DEPS_DIR) && pwd)//" DIST_VERSION="$$V" \
	  $(DOTCL) scripts/gen-dist.lisp 2>&1 | tee $(RELEASE_DIR)/gen.log; \
	if grep -q '^;; WARNING: cannot read ' $(RELEASE_DIR)/gen.log; then \
	  { echo "gen-dist could not read these .asd files (a system is missing from scripts/read-deps.txt):"; \
	    grep -A1 '^;; WARNING: cannot read ' $(RELEASE_DIR)/gen.log; } | tee -a $(SUMMARY); \
	  exit 1; \
	fi; \
	prev=$$(ls docs/dotcl | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}$$' | grep -v "^$$V$$" | sort | tail -1); \
	gone=$$(comm -23 <(cut -d' ' -f1-3 "docs/dotcl/$$prev/systems.txt" | sort) <(cut -d' ' -f1-3 "docs/dotcl/$$V/systems.txt" | sort)); \
	if [ -n "$$gone" ]; then \
	  { echo "systems that disappeared since $$prev (release by hand if this is intended):"; echo "$$gone"; } | tee -a $(SUMMARY); \
	  exit 1; \
	fi; \
	{ grep '^;; UPLOAD: ' $(RELEASE_DIR)/gen.log | sed 's/^;; UPLOAD: //' || true; } > $(RELEASE_DIR)/uploads.txt; \
	echo "tarballs to attach:"; cat $(RELEASE_DIR)/uploads.txt

# The new tarballs must load on dotcl before they are published.
release-check-loadable:
	$(DOTCL) scripts/check-loadable.lisp

# Step 1 of publishing: a draft release holding the tarballs. A draft is not
# public and can be deleted.
release-draft:
	@set -eu; V=$$(cat $(RELEASE_DIR)/version); \
	$(GH) release create "dist-$$V" --draft --title "Dist $$V" \
	  --notes "Dist $$V (generated by make release)" $$(cat $(RELEASE_DIR)/uploads.txt)

# Step 2: the docs (the dist index) go to master.
release-push-docs:
	@set -eu; V=$$(cat $(RELEASE_DIR)/version); \
	$(GIT) add docs source-ledger.lisp; \
	$(GIT) -c user.name="$${DIST_RELEASE_NAME:-github-actions[bot]}" \
	  -c user.email="$${DIST_RELEASE_EMAIL:-41898282+github-actions[bot]@users.noreply.github.com}" \
	  commit -m "Dist $$V"; \
	$(PUSH)

# Step 3: publish the release; the tag lands on the pushed commit.
release-publish:
	@set -eu; V=$$(cat $(RELEASE_DIR)/version); \
	$(GH) release edit "dist-$$V" --draft=false --target "$$($(GIT) rev-parse HEAD)"

# Every asset every releases.txt names is downloaded and its size and md5 checked.
release-check-assets:
	LEDGER_CHECK_NETWORK=1 $(SBCL) --script scripts/validate.lisp
