# itpertalife/.github

Reusable CI/CD workflows bersama untuk PLICore. Menghilangkan duplikasi `ci.yml`
di tiap repo service.

## Workflow tersedia

### `reusable-dotnet-sonar.yml` (backend .NET)
Build + test (opencover) + SonarCloud Quality Gate (`sonar.qualitygate.wait=true`).

Pakai di repo service, file `.github/workflows/ci.yml`:
```yaml
name: CI
on:
  push: { branches: ['**'] }
  pull_request:
  workflow_dispatch: {}
jobs:
  ci:
    uses: itpertalife/.github/.github/workflows/reusable-dotnet-sonar.yml@main
    with:
      build_target: PLI.Auth.Service.sln
      sonar_project_key: itpertalife_pli-auth-service
    secrets:
      SONAR_TOKEN: ${{ secrets.SONAR_TOKEN }}
```

### `reusable-node-sonar.yml` (frontend)
Lint + type-check + test(+coverage) + build + SonarCloud Quality Gate.
```yaml
name: CI
on:
  push: { branches: [main] }
  pull_request: { branches: [main] }
jobs:
  ci:
    uses: itpertalife/.github/.github/workflows/reusable-node-sonar.yml@main
    with:
      sonar_project_key: itpertalife_pli-frontend-web
    secrets:
      SONAR_TOKEN: ${{ secrets.SONAR_TOKEN }}
```

## Prasyarat
- Organization/repo secret `SONAR_TOKEN`.
- Project SonarCloud per repo, key `itpertalife_<repo>`, org `itpertalife`.
- `sonar-project.properties` opsional (untuk .NET, key diteruskan lewat input).

## Branch protection
Jadikan job **"Build, Test & SonarCloud"** (BE) / **"SonarCloud Quality Gate"**
(FE) sebagai required status check. Lihat pli-docs `operations/ci-standardization-runbook.md`.
