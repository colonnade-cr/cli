require "./querious-cli"

exit Querious::CLI::App.new(Querious::CLI::App.parallel_session).run_argv(ARGV)
