//! NexCore on the laptop: the bridge for the app, its guard, and commands to
//! type, all in one program. See cli.rs for what it can do.

mod automations;
mod bridge;
mod chatfiles;
mod chats;
mod chattools;
mod cli;
mod client;
mod config;
mod control;
mod engine;
mod events;
mod files;
mod guard;
mod http;
mod inside;
mod insights;
mod jobs;
mod laptop;
mod logs;
mod os;
mod projects;
mod pty;
mod sampler;
mod scheduler;
mod screen;
mod security;
mod services;
mod shell;
mod speed;
mod terminals;
mod updates;
mod util;
mod watchdog;

fn main() {
    std::process::exit(cli::main());
}
