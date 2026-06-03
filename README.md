# appd_hr_generator
Create AppDynamics health rules from one or more JSON templates.

## Modes
- `-m default` (default): apply all templates selected by `template_files_regex` to each matched application.
- `-m backend`: iterate matched backends and apply each selected template per backend.

## Template selection
Configure `template_files_regex` in the config file. The script scans the `templates` directory and selects files whose names match this regex.
