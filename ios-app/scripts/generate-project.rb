#!/usr/bin/env ruby
# 產生 LineDraw.xcodeproj（需要 `gem install xcodeproj`）。不寫入個人 Team；自行在 Xcode 設定簽署。
require 'xcodeproj'
root = File.expand_path('..', __dir__)
deployment = '17.0'   # WKWebsiteDataStore(forIdentifier:) 需要 iOS 17
project = Xcodeproj::Project.new(File.join(root, 'LineDraw.xcodeproj'))
app = project.new_target(:application, 'LineDraw', :ios, deployment)
app.product_name = 'LineDraw'
group = project.main_group.new_group('App', 'App')
Dir.glob(File.join(root, 'App', '*.swift')).sort.each { |p| app.source_build_phase.add_file_reference(group.new_file(File.basename(p))) }
group.new_file('Info.plist')
resources = project.main_group.new_group('Resources', 'Resources')
app.resources_build_phase.add_file_reference(resources.new_file('Assets.xcassets'))
%w[THIRD_PARTY_NOTICES.txt LineDraw-LICENSE.txt].each { |n| app.resources_build_phase.add_file_reference(resources.new_file(n)) }

pkg = project.new(Xcodeproj::Project::Object::XCLocalSwiftPackageReference)
pkg.relative_path = 'Core'
project.root_object.package_references << pkg
product = project.new(Xcodeproj::Project::Object::XCSwiftPackageProductDependency)
product.product_name = 'LineDrawCore'; product.package = pkg
app.package_product_dependencies << product
buildfile = project.new(Xcodeproj::Project::Object::PBXBuildFile)
buildfile.product_ref = product
app.frameworks_build_phase.files << buildfile

app.build_configurations.each do |c|
  c.build_settings.merge!(
    'PRODUCT_BUNDLE_IDENTIFIER' => 'com.beybladehunter.linedraw.ios', 'SWIFT_VERSION' => '5.0',
    'GENERATE_INFOPLIST_FILE' => 'NO', 'INFOPLIST_FILE' => 'App/Info.plist', 'TARGETED_DEVICE_FAMILY' => '1,2',
    'CODE_SIGN_STYLE' => 'Automatic', 'MARKETING_VERSION' => '2.0.0', 'CURRENT_PROJECT_VERSION' => '19',
    'IPHONEOS_DEPLOYMENT_TARGET' => deployment, 'ASSETCATALOG_COMPILER_APPICON_NAME' => 'AppIcon',
    'ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME' => 'AccentColor', 'ENABLE_PREVIEWS' => 'YES')
  c.build_settings['SWIFT_ACTIVE_COMPILATION_CONDITIONS'] = 'DEBUG $(inherited)' if c.name == 'Debug'
end

ui = project.new_target(:ui_test_bundle, 'LineDrawUITests', :ios, deployment)
ui.add_dependency(app)
ug = project.main_group.new_group('UITests', 'UITests')
Dir.glob(File.join(root, 'UITests', '*.swift')).sort.each { |p| ui.source_build_phase.add_file_reference(ug.new_file(File.basename(p))) }
ui.build_configurations.each do |c|
  c.build_settings.merge!('PRODUCT_BUNDLE_IDENTIFIER' => 'com.beybladehunter.linedraw.ios.uitests', 'SWIFT_VERSION' => '5.0',
    'GENERATE_INFOPLIST_FILE' => 'YES', 'TEST_TARGET_NAME' => 'LineDraw', 'CODE_SIGN_STYLE' => 'Automatic', 'TARGETED_DEVICE_FAMILY' => '1,2',
    'IPHONEOS_DEPLOYMENT_TARGET' => deployment)
end
project.save
scheme = Xcodeproj::XCScheme.new
scheme.add_build_target(app); scheme.add_test_target(ui); scheme.set_launch_target(app)
scheme.save_as(project.path, 'LineDraw', true)
puts project.path
