require 'xcodeproj'
p = Xcodeproj::Project.new('Paylas.xcodeproj')
a = p.new_target(:application, 'PaylasDeneme', :ios, '17.0', nil, :swift)
t = p.new_target(:ui_test_bundle, 'PaylasTest', :ios, '17.0', nil, :swift)
g = p.main_group
a.add_file_references([g.new_file('Ana.swift')]); t.add_file_references([g.new_file('Deneme.swift')])
t.add_dependency(a)
[a, t].each { |h| h.build_configurations.each { |c|
  c.build_settings.merge!('GENERATE_INFOPLIST_FILE' => 'YES', 'PRODUCT_BUNDLE_IDENTIFIER' => "app.styleland.test.#{h.name.downcase}", 'SWIFT_VERSION' => '5.0', 'INFOPLIST_KEY_UILaunchScreen_Generation' => 'YES', 'PRODUCT_NAME' => h.name)
  c.build_settings['TEST_TARGET_NAME'] = 'PaylasDeneme' if h == t } }
p.save
s = Xcodeproj::XCScheme.new; s.add_build_target(a); s.add_test_target(t); s.set_launch_target(a)
s.save_as(p.path, 'Paylas', true)
