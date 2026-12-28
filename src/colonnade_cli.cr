require "./colonnade-cli"

exit Colonnade::CLI::App.new(Colonnade::CLI::App.parallel_session).run_argv(ARGV)
