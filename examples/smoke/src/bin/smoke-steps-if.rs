//! Rooted at `pipeline_steps_if`. Golden pins `if` arms as `steps:`
//! inside a `#[workflow(steps)]`.

fn main() {
    cargo_athena::entrypoint!(cargo_athena_example_smoke::pipeline_steps_if);
}
