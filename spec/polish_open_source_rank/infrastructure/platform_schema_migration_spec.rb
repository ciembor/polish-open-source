# frozen_string_literal: true

RSpec.describe PolishOpenSourceRank::Infrastructure::PlatformSchemaMigration do
  it 'bootstraps a fresh database with the current schema' do
    database = open_database

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(database.fetch_value("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'users'")).to eq(1)
    expect(
      database.fetch_value("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'crawl_job_runs'")
    ).to eq(1)
    expect(database.fetch_value(package_table_sql('job_work_events'))).to eq(1)
    expect(database.fetch_value(package_table_sql('package_crawl_runs'))).to eq(1)
    expect(database.fetch_value(package_table_sql('registry_package_snapshots'))).to eq(1)
    expect(database.fetch_value(package_table_sql('public_snapshot_publications'))).to eq(1)
    expect(database.table_info('users').map { |column| column.fetch('name') }).to include(
      'platform',
      'avatar_hidden',
      'profile_deleted'
    )
    expect(database.table_info('user_monthly_stats').map { |column| column.fetch('name') })
      .to include('merged_pull_requests_count')
    expect(database.table_info('organization_monthly_stats').map { |column| column.fetch('name') })
      .to include('merged_pull_requests_count', 'members_count')
    expect(database.fetch_value(package_table_sql('published_badges'))).to eq(1)
  end

  it 'creates package ranking tables and indexes in a fresh database' do
    database = open_database

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(package_tables(database)).to include(
      'package_crawl_runs',
      'package_repository_scans',
      'package_manifests',
      'registry_packages',
      'registry_package_links',
      'registry_package_snapshots'
    )
    expect(package_indexes(database)).to include(
      'idx_package_repository_scans_status_period',
      'idx_package_manifests_ecosystem_name',
      'idx_registry_package_links_lookup',
      'idx_registry_package_snapshots_ecosystem_downloads',
      'idx_registry_package_snapshots_ecosystem_dependents'
    )
  end

  it 'creates publication cache tables in a fresh database' do
    database = open_database

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(database.fetch_value(package_table_sql('public_snapshot_publications'))).to eq(1)
    expect(database.fetch_value(package_table_sql('published_badges'))).to eq(1)
  end

  it 'migrates a legacy GitHub-only database to platform-qualified records' do
    database = open_database
    database.execute_batch(legacy_schema_sql)
    database.execute(
      'INSERT INTO users(github_id, login, html_url, updated_at) VALUES(1, ?, ?, ?)',
      ['alice', 'https://github.com/alice', 'now']
    )

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(database.fetch_value('SELECT platform FROM users WHERE github_id = 1')).to eq('github')
    expect(database.table_info('users').map { |column| column.fetch('name') }).to include('platform')
  end

  it 'rolls back a failed legacy migration before old tables are dropped' do
    database = open_database
    database.execute_batch(legacy_schema_sql)
    database.execute(
      'INSERT INTO users(github_id, login, html_url, updated_at) VALUES(1, ?, ?, ?)',
      ['alice', 'https://github.com/alice', 'now']
    )

    migration = described_class.new(database, 'CREATE TABLE users(broken')

    expect { migration.bootstrap! }.to raise_error(StandardError)
    expect(table_exists?(database, 'users')).to be(true)
    expect(table_exists?(database, 'users_old')).to be(false)
    expect(database.fetch_value('SELECT login FROM users WHERE github_id = 1')).to eq('alice')
    expect(database.fetch_value('PRAGMA foreign_keys')).to eq(1)
  end

  it 'keeps bootstrapping idempotent when the schema is current' do
    database = open_database
    migration = described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql)

    migration.bootstrap!

    expect { migration.bootstrap! }.not_to raise_error
    expect(database.fetch_value("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'users'")).to eq(1)
  end

  it 'preserves historical repository IDs when a full name is reused' do
    database = open_database
    schema = PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql
    owner_key = '  FOREIGN KEY(platform, owner_github_id) REFERENCES users(platform, github_id)'
    legacy_schema = schema.sub(owner_key) do |key|
      "  UNIQUE(platform, full_name),\n#{key}"
    end
    database.execute_batch(legacy_schema)
    database.execute(<<~SQL)
      INSERT INTO users(platform, github_id, login, html_url, updated_at)
      VALUES('github', 1, 'alice', 'url', 'now')
    SQL
    database.execute(<<~SQL)
      INSERT INTO repositories(platform, github_id, owner_github_id, owner_login, name, full_name, html_url,
                               fork, archived, updated_at)
      VALUES('github', 10, 1, 'alice', 'app', 'alice/app', 'url', 0, 0, 'now')
    SQL

    described_class.new(database, schema).bootstrap!

    database.execute(<<~SQL)
      INSERT INTO repositories(platform, github_id, owner_github_id, owner_login, name, full_name, html_url,
                               fork, archived, updated_at)
      VALUES('github', 11, 1, 'alice', 'app', 'alice/app', 'url', 0, 0, 'now')
    SQL
    expect(database.fetch_value("SELECT COUNT(*) FROM repositories WHERE full_name = 'alice/app'")).to eq(2)
    expect(database.fetch_all('PRAGMA foreign_key_check')).to be_empty
  end

  it 'seeds the current public publication from the latest completed public period' do
    database = open_database
    database.execute_batch(PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql)
    seed_completed_public_period(database, '2025-04-01')
    seed_completed_public_period(database, '2026-04-01')
    seed_completed_public_period(database, '2026-05-01', status: 'running')

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(database.fetch_all(publication_statuses_sql)).to eq(
      [
        { period_start: '2025-04-01', status: 'superseded' },
        { period_start: '2026-04-01', status: 'published' }
      ]
    )
  end

  it 'adds new monthly metric columns to an existing current schema' do
    database = open_database
    database.execute_batch(legacy_current_schema_sql)

    described_class.new(database, PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql).bootstrap!

    expect(database.table_info('user_monthly_stats').map { |column| column.fetch('name') })
      .to include('merged_pull_requests_count')
    expect(database.table_info('users').map { |column| column.fetch('name') }).to include(
      'avatar_hidden',
      'profile_deleted'
    )
    expect(database.table_info('organization_monthly_stats').map { |column| column.fetch('name') })
      .to include('merged_pull_requests_count', 'members_count')
  end

  def open_database
    path = File.join(Dir.mktmpdir, 'rank.sqlite3')
    PolishOpenSourceRank::Shared::Infrastructure::SQLite::Database.open(path)
  end

  def table_exists?(database, table_name)
    !database.fetch_value(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table_name]
    ).nil?
  end

  def package_table_sql(table_name)
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '#{table_name}'"
  end

  def package_tables(database)
    database.fetch_all(<<~SQL).map { |row| row.fetch(:name) }
      SELECT name FROM sqlite_master
      WHERE type = 'table' AND name LIKE 'package_%' OR name LIKE 'registry_package%'
    SQL
  end

  def package_indexes(database)
    database.fetch_all(<<~SQL).map { |row| row.fetch(:name) }
      SELECT name FROM sqlite_master
      WHERE type = 'index' AND name LIKE 'idx_package_%' OR name LIKE 'idx_registry_package%'
    SQL
  end

  def publication_statuses_sql
    'SELECT period_start, status FROM public_snapshot_publications ORDER BY period_start'
  end

  def seed_completed_public_period(database, period_start, status: 'finished')
    database.execute(
      'INSERT INTO sync_runs(period_start, period_end, status, started_at, finished_at) VALUES (?, ?, ?, ?, ?)',
      [period_start, Date.parse(period_start).next_month.to_s, status, '2026-06-01T00:00:00Z', nil]
    )
    database.execute(
      'INSERT OR IGNORE INTO users(platform, github_id, login, html_url, updated_at) VALUES (?, ?, ?, ?, ?)',
      ['github', 1, 'alice', 'https://github.com/alice', '2026-06-01T00:00:00Z']
    )
    database.execute(user_stats_sql, [period_start])
  end

  def user_stats_sql
    <<~SQL
      INSERT INTO user_monthly_stats(
        period_start, platform, user_github_id, login, city, country, public_repo_count,
        total_stars, monthly_stars_delta, merged_pull_requests_count, updated_at
      )
      VALUES (?, 'github', 1, 'alice', 'Kraków', 'Poland', 1, 10, 1, 0, '2026-06-01T00:00:00Z')
    SQL
  end

  def legacy_schema_sql
    <<~SQL
      CREATE TABLE sync_runs (id INTEGER PRIMARY KEY AUTOINCREMENT, period_start TEXT NOT NULL UNIQUE,
        period_end TEXT NOT NULL, status TEXT NOT NULL, started_at TEXT NOT NULL, finished_at TEXT, error TEXT);
      CREATE TABLE candidate_users (period_start TEXT NOT NULL, github_id INTEGER NOT NULL, login TEXT NOT NULL,
        source_query TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', error TEXT,
        created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, updated_at TEXT NOT NULL, PRIMARY KEY(period_start, login));
      CREATE TABLE users (github_id INTEGER PRIMARY KEY, login TEXT NOT NULL UNIQUE, name TEXT, location_raw TEXT,
        city TEXT, country TEXT, email TEXT, homepage TEXT, html_url TEXT NOT NULL, avatar_url TEXT, updated_at TEXT NOT NULL);
      CREATE TABLE user_monthly_stats (period_start TEXT NOT NULL, user_github_id INTEGER NOT NULL, login TEXT NOT NULL,
        city TEXT, country TEXT, public_repo_count INTEGER NOT NULL, total_stars INTEGER NOT NULL,
        monthly_stars_delta INTEGER NOT NULL, public_activity_count INTEGER NOT NULL, updated_at TEXT NOT NULL,
        PRIMARY KEY(period_start, user_github_id));
      CREATE TABLE repositories (github_id INTEGER PRIMARY KEY, owner_github_id INTEGER NOT NULL,
        owner_login TEXT NOT NULL, name TEXT NOT NULL, full_name TEXT NOT NULL UNIQUE, description TEXT,
        html_url TEXT NOT NULL, homepage TEXT, language TEXT, fork INTEGER NOT NULL, archived INTEGER NOT NULL,
        updated_at TEXT NOT NULL);
      CREATE TABLE repository_monthly_stats (period_start TEXT NOT NULL, repository_github_id INTEGER NOT NULL,
        owner_github_id INTEGER NOT NULL, owner_login TEXT NOT NULL, owner_city TEXT, owner_country TEXT,
        stargazers_count INTEGER NOT NULL, monthly_stars_delta INTEGER NOT NULL, updated_at TEXT NOT NULL,
        PRIMARY KEY(period_start, repository_github_id));
    SQL
  end

  def legacy_current_schema_sql
    <<~SQL
      CREATE TABLE users (
        platform TEXT NOT NULL DEFAULT 'github',
        github_id INTEGER NOT NULL,
        login TEXT NOT NULL,
        html_url TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY(platform, github_id),
        UNIQUE(platform, login)
      );
      CREATE TABLE organizations (
        platform TEXT NOT NULL DEFAULT 'github',
        github_id INTEGER NOT NULL,
        login TEXT NOT NULL,
        html_url TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY(platform, github_id),
        UNIQUE(platform, login)
      );
      CREATE TABLE user_monthly_stats (
        period_start TEXT NOT NULL,
        platform TEXT NOT NULL DEFAULT 'github',
        user_github_id INTEGER NOT NULL,
        login TEXT NOT NULL,
        city TEXT,
        country TEXT,
        public_repo_count INTEGER NOT NULL,
        total_stars INTEGER NOT NULL,
        monthly_stars_delta INTEGER NOT NULL,
        public_activity_count INTEGER NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY(period_start, platform, user_github_id)
      );
      CREATE TABLE organization_monthly_stats (
        period_start TEXT NOT NULL,
        platform TEXT NOT NULL DEFAULT 'github',
        organization_github_id INTEGER NOT NULL,
        login TEXT NOT NULL,
        city TEXT,
        country TEXT,
        public_repo_count INTEGER NOT NULL,
        total_stars INTEGER NOT NULL,
        monthly_stars_delta INTEGER NOT NULL,
        updated_at TEXT NOT NULL,
        PRIMARY KEY(period_start, platform, organization_github_id)
      );
    SQL
  end
end
