pub const CliError = error{
    UnknownCommand,
    MissingArguments,
    InvalidNumber,
    UnknownOption,
    InvalidFilter,
};
