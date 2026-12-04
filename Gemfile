source "https://rubygems.org"

gemspec

group :test do
  gem "minitest", "6.1.0"

  gem "ruby_memcheck", "3.0.1" if Gem::Platform.local.os == "linux"

  gem "rake-compiler", "1.3.3"
  gem "rake-compiler-dock", "1.13.0.rc1"
end

group :development do
  gem "rdoc", "8.1.0"

  gem "rubocop-minitest", "0.41.0", require: false
  gem "standard", "1.57.0", require: false
end
