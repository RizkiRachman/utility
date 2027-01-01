# Simplify

Behavior-preserving code simplification and readability-focused refactoring for AI coding agents.

![skill](https://img.shields.io/badge/skill-simplify-8250DF) ![scope](https://img.shields.io/badge/changes-behavior%20preserving-1F883D)

## Table of Contents

1. [Overview](#overview)
2. [Usage](#usage)
3. [Scope](#scope)
4. [Source](#source)
5. [Installation](#installation)

## Overview

Simplify reviews and rewrites code for clarity without changing behavior: readability, maintainability, and reducing unnecessary complexity. In this engine it is a runnable skill under `/opt/engine/skills/simplify/`, loaded on demand with `/skill simplify`. It typically runs after the `developer` or `fixer` agent lands a change and before `quality-analyst` review.

## Usage

- Load with `/skill simplify`; the full run and checklist live in [SKILL.md](SKILL.md).
- Typical order: implement (developer or fixer) -> simplify pass -> independent review (quality-analyst).
- Run it only after behavior is understood and covered by tests; simplification is a readability step, not a redesign.

## Scope

- Reduce complexity without changing behavior.
- Improve naming, remove dead code and redundant abstraction.
- Preserve public interfaces and test outcomes.

## Source

Adapted from Addy Osmani's
[`code-simplification` skill](https://github.com/addyosmani/agent-skills/blob/main/skills/code-simplification/SKILL.md),
packaged per the engine's skill conventions (`doc/skill-conventions.md`).

## Installation

Bundled with the engine: this directory ships under `/opt/engine/skills/simplify/` and is copied into `~/.config/opencode/skills/` at container build. No separate installer step; rebuild the image to pick up changes.

