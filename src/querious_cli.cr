require "./querious-cli"

exit Querious::CLI::App.new.run_argv(ARGV)
