## Summary

<!-- Briefly describe what changed and why. -->

## Type of Change

- [ ] `feat`: New feature
- [ ] `fix`: Bug fix / platform compatibility
- [ ] `refactor`: Internal code restructuring (no behavior change)
- [ ] `perf`: Performance optimization
- [ ] `docs`: Documentation only
- [ ] `ci` / `chore`: CI/CD, scripts, release, or tooling

## Verification Checklist

- [ ] `zig fmt --check src/ build.zig check_arch.zig`
- [ ] `zig build check-arch` (`19 modules verified`)
- [ ] `zig build test-all -Doptimize=Debug`
- [ ] `./scripts/check-version.sh`
- [ ] `sh -n install.sh scripts/*.sh` (if shell scripts touched)

## Breaking Changes

<!-- List any breaking CLI, RPC, or config changes, or write "None". -->
None
