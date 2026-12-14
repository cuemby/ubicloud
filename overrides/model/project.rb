# frozen_string_literal: true

# Example override. It is loaded only when OVERRIDE_DIR points at the
# overrides directory: Overrider maps model/project.rb to
# <OVERRIDE_DIR>/model/project.rb, loads this file when Project is defined,
# and prepends PrependMethods and PrependClassMethods onto Project, so
# methods defined here run before Project's own and can call super.
class Project
  module PrependClassMethods
    def overrides_loaded?
      true
    end
  end
end
