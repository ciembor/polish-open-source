# frozen_string_literal: true

RSpec.describe File do
  let(:root) { described_class.expand_path('../..', __dir__) }

  it 'health-gates deploys and keeps a one-step rollback slot' do
    script = described_class.read(described_class.join(root, 'scripts/deploy.sh'))

    expect(script).to include(
      'DEPLOY_ACTION',
      'PREVIOUS_IMAGE_NAME',
      'ROLLBACK_CANDIDATE_IMAGE_NAME',
      'assert_production_session_secret',
      'assert_internal_basic_auth',
      'refresh_public_database_snapshot',
      'sudo systemctl stop "${SERVICE_NAME}"',
      'scripts/prepare_public_database_swap.py',
      'bundle exec ruby bin/publish_snapshot --refresh-public-database',
      'SESSION_SECRET in ${env_file} must be at least 64 characters before deploy.',
      'INTERNAL_BASIC_AUTH_PASSWORD in ${env_file} must be at least 32 characters before deploy.',
      'ConnectTimeout=15',
      'ServerAliveInterval=15',
      'rsync -az --delete',
      'curl -fsSL -o /dev/null "http://127.0.0.1:9293/healthz"',
      'curl -fsSL -o /dev/null "${PUBLIC_BASE_URL}/people"',
      'No previous image available for rollback'
    )
  end

  it 'prunes only this project podman artifacts after successful deploys' do
    script = described_class.read(described_class.join(root, 'scripts/deploy.sh'))

    expect(script).to include(
      'cleanup_project_podman_artifacts "${RELEASE_IMAGE_NAME}"',
      'cleanup_project_podman_artifacts',
      'sudo podman ps -a --format \'{{.Names}}\'',
      'sudo podman images --format \'{{.Repository}}:{{.Tag}}\'',
      'local image_repository="${IMAGE_NAME%:*}"',
      '"${image_repository}:"*',
      '"${SERVICE_NAME}-"*'
    )
  end

  it 'lets GitHub Actions dispatch either a deploy or a one-step rollback' do
    workflow = described_class.read(described_class.join(root, '.github/workflows/deploy.yml'))

    expect(workflow).to include(
      'workflow_dispatch:',
      'type: choice',
      '- deploy',
      '- rollback',
      'timeout-minutes: 20',
      'DEPLOY_ACTION:',
      'run: scripts/deploy.sh "$DEPLOY_ACTION"'
    )
  end

  it 'builds and smoke-tests the production container before deploy' do
    workflow = described_class.read(described_class.join(root, '.github/workflows/deploy.yml'))

    expect(workflow).to include(
      'container-smoke:',
      'ruby-version: "4.0.5"',
      'docker build --pull -t polish-open-source-rank:ci .',
      'SESSION_SECRET=container-smoke-session-secret-for-polish-open-source-rank-ci-2026',
      'INTERNAL_BASIC_AUTH_USERNAME=container-smoke-ops',
      'INTERNAL_BASIC_AUTH_PASSWORD=container-smoke-internal-basic-auth-secret',
      'curl -fsS http://127.0.0.1:9293/healthz',
      'container must not run as root',
      'runtime dirs are not writable',
      '- container-smoke'
    )
  end
end
