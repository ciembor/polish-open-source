# frozen_string_literal: true

RSpec.describe PolishOpenSourceRank::Web::App do
  let(:connections) { [] }
  let(:app) do
    Class.new(described_class) do
      set :raise_errors, true
      set :show_exceptions, false
    end
  end
  let(:request) { Rack::MockRequest.new(app) }

  around do |example|
    previous_environment = ENV.to_h
    Dir.mktmpdir do |directory|
      ENV['DATABASE_URL'] = "sqlite://#{directory}/working.sqlite3"
      ENV['PUBLIC_DATABASE_URL'] = "sqlite://#{directory}/public.sqlite3"
      database = PolishOpenSourceRank::Shared::Infrastructure::SQLite::Database.open("#{directory}/public.sqlite3")
      database.execute_batch(PolishOpenSourceRank::Infrastructure::SQLiteSchema.sql)
      database.execute(<<~SQL)
        INSERT INTO public_snapshot_publications(period_start, status, created_at, updated_at)
        VALUES ('2026-11-01', 'published', '2026-12-01T00:00:00Z', '2026-12-01T00:00:00Z')
      SQL
      database.close
      example.run
    end
  ensure
    ENV.replace(previous_environment)
  end

  before do
    allow(Sequel).to receive(:connect).and_wrap_original do |connect, *arguments|
      connect.call(*arguments).tap { |database| connections << database }
    end
  end

  it 'releases SQLite resources after repeated requests, including early halts' do
    registered_databases = Sequel::DATABASES.dup
    3.times do
      response = request.get('/people')
      expect(response.status).to eq(200)
      expect(request.get('/people', 'HTTP_IF_NONE_MATCH' => response['ETag']).status).to eq(304)
      expect(request.get('/users/github/missing').status).to eq(404)
    end

    expect(connections).not_to be_empty
    expect(connections.map { |database| database.pool.size }).to all(eq(0))
    expect(Sequel::DATABASES).to eq(registered_databases)
  end

  it 'releases a connection when request dispatch raises' do
    allow(PolishOpenSourceRank::Contexts::Publication::Infrastructure::SQLite::SQLiteCacheRevisionReadModel)
      .to receive(:new).and_raise('read model failed')

    expect { request.get('/people') }.to raise_error(RuntimeError, 'read model failed')
    expect(connections).not_to be_empty
    expect(connections.map { |database| database.pool.size }).to all(eq(0))
    expect(Sequel::DATABASES & connections).to be_empty
  end
end
