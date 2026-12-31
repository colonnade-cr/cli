require "./queryflow-cli"

exit QueryFlow::CLI::App.new(QueryFlow::CLI::App.parallel_session).run_argv(ARGV)
