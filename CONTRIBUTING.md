# Contributing to Tamias

Thank you for contributing to **Tamias**! This document provides technical instructions for set up, writing tests, submitting issues, and proposing Merge/Pull Requests.

---

## Development Environment Setup

Tamias does **not require administrator privileges** for local development.

1. **Clone the repository:**
   ```powershell
   git clone [https://github.com/yorgabr/Tamias.git](https://github.com/yorgabr/Tamias.git)
   cd Tamias
   ```

2. **Initialize development dependencies:**
   Execute the bootstrapper script to install `Pester 5+`, `PSScriptAnalyzer`, and `Invoke-Build` into your `$env:PSModulePath` under `CurrentUser` scope:
   ```powershell
   .\Initialize-DevEnvironment.ps1
   ```

---

## Code Standards & Style Requirements

* **PowerShell 5.1 Compatibility:** Do not introduce syntaxes unique to PowerShell 7+ (e.g., ternary operators `? :` or null-coalescing `??`).
* **Docstrings:** All exported and private functions must include Comment-Based Help blocks (`.SYNOPSIS`, `.DESCRIPTION`, `.PARAMETER`).
* **Code Intent Comments:** Every non-obvious code block must feature explanatory comments describing its architectural purpose. Avoid prefixes like `"Purpose: "`.
* **Static Analysis:** Code must yield 0 warnings or errors under `PSScriptAnalyzer`.

To verify compliance locally:
```powershell
Invoke-Build -Task Analyze -File .\tamias.build.ps1
```

---

## Testing Guidelines (Pester 5+)

All new functionality or bug fixes **must** include corresponding unit tests in `tests/Unit/`.

* All filesystem operations, sub-process executions, and network requests **must be 100% mocked**.
* Use Pester 5 block syntax (`BeforeAll`, `Describe`, `Context`, `It`, `Should`).

Run the test suite locally:
```powershell
Invoke-Build -Task Test -File .\tamias.build.ps1
```

---

## Submitting Pull Requests (MR/PR)

1. **Create a Feature Branch:**
   ```powershell
   git checkout -b feature/my-new-feature
   ```
2. **Commit Changes:** Write clear, professional commit messages.
3. **Execute Full Pipeline:** Ensure `Invoke-Build` passes completely before pushing.
4. **Open Pull Request:** Target the `main` branch, describing the architectural intent and referencing any related issues.