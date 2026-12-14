require 'set'

class SchoolsController < ApplicationController
  include Puavo::Integrations
  include Puavo::PuavomenuEditor

  # GET /schools
  # GET /schools.xml
  def index
    if test_environment? || ['application/json', 'application/xml'].include?(request.format)
      old_legacy_schools_index
    else
      new_cool_schools_index
    end
  end

  def old_legacy_schools_index
    @schools = School.all_with_permissions current_user

    respond_to do |format|
      # If the (non-owner) user can administrate only one school, go directly to the school's dashboard
      # (there's nothing on the schools index page for them)
      if @schools.count < 2 && !current_user.organisation_owner?
        format.html { redirect_to(school_path(@schools.first)) }
        format.json { render json: @schools }
      else
        format.html # index.html.erb
        format.json { render json: @schools }
      end
    end
  end

  def new_cool_schools_index
    @is_owner = is_owner?

    # To which schools does this user have access to? We only need the school PuavoIDs.
    # TODO: The IDs could be extracted from the DNs. But that needs string parsing or regexps.
    school_ids = School.search_as_utf8(
      filter: @is_owner ? '' : "(puavoSchoolAdmin=#{current_user.dn.to_s})",
      attributes: ['puavoId']
    ).collect { |_, s| s['puavoId'][0] }

    respond_to do |format|
      # If the (non-owner) user can administrate only one school, go directly to the school's dashboard
      # (there's nothing on the schools index page for them)
      if school_ids.count < 2 && !@is_owner
        format.html { redirect_to("/users/schools/#{school_ids[0]}") }
      else
        format.html # index.html.erb
      end
    end
  end

  def schools_list
    @is_owner = is_owner?

    # The "member" attribute is included so that we'll know how many members each school has.
    # The attribute is not sent to the client.
    raw_schools = School.search_as_utf8(
      filter: @is_owner ? '' : "(puavoSchoolAdmin=#{current_user.dn.to_s})",
      attributes: %w[
        cn
        createTimestamp
        description
        displayName
        facsimileTelephoneNumber
        l
        member
        modifyTimestamp
        postalAddress
        postalCode
        postOfficeBox
        puavoAllowGuest
        puavoAutomaticImageUpdates
        puavoConf
        puavoDeviceAutoPowerOffMode
        puavoDeviceImage
        puavoDeviceOffHour
        puavoDeviceOnHour
        puavoExternalId
        puavoId
        puavoImageSeriesSourceURL
        puavoLocale
        puavoNamePrefix
        puavoNotes
        puavoPersonalDevice
        puavoSchoolCode
        puavoSchoolHomePageURL
        puavoSchoolOID
        puavoTag
        puavoTimezone
        st
        street
        telephoneNumber
      ]
    )

    # List boot servers
    boot_servers = {}

    Server.search_as_utf8(
      filter: '(puavoSchool=*)',
      attributes: %w[puavoId puavoHostname puavoSchool]
    ).each do |_, bs|
      bs['puavoSchool'].each do |dn|
        boot_servers[dn] ||= []
        boot_servers[dn] << {
          name: bs['puavoHostname'][0],
          id: bs['puavoId'][0].to_i
        }
      end
    end

    # Count members, groups and devices by school
    member_counts = {}

    raw_schools.each do |dn, school|
      if school.include?('member')
        member_counts[dn] = school['member'].count
        school.delete('member')
      end
    end

    group_counts = Group.search(
      filter: '(objectClass=puavoEduGroup)',
      attributes: ['puavoSchool']
    ).collect { |_, group| group['puavoSchool'][0] }.tally

    # The device counter also makes a list of ERS servers in each school
    device_counts = {}
    ers = {}

    Device.search(
      filter: '(objectClass=device)',
      attributes: ['puavoSchool', 'puavoId', 'puavoHostname', 'puavoDisplayName', 'puavoConf']
    ).each do |dn, device|
      next unless device.include?('puavoSchool')

      school_dn = device['puavoSchool'][0]
      school_id = school_dn.match(/^puavoId=([^,]+)/).to_a[1]

      device_counts[school_dn] ||= 0
      device_counts[school_dn] += 1

      # Is this device an ERS server?
      if device.include?('puavoConf')
        begin
          conf = JSON.parse(device['puavoConf'][0])

          if conf.fetch('puavo.profile.ers', nil) == 'true'
            ers[school_dn] ||= []

            name = device.include?('puavoDisplayName') ?
              device['puavoDisplayName'][0] :
              device['puavoHostname'][0]

            ers[school_dn] << {
              name: name,
              link: "/devices/#{school_id}/devices/#{device['puavoId'][0]}"
            }
          end
        rescue StandardError
        end
      end
    end

    # Integrations
    integrations = {}

    raw_schools.each do |dn, school|
      integrations[dn] = get_school_integrations_by_type(@organisation_name, school['puavoId'][0].to_i)
    end

    render json: {
      schools: raw_schools,
      boot_servers: boot_servers,
      member_counts: member_counts,
      group_counts: group_counts,
      device_counts: device_counts,
      ers: ers,
      integrations: integrations,
      releases: get_releases()
    }
  end

  # GET /schools/1
  # GET /schools/1.xml
  def show
    @school = School.find(params[:id])

    # Count devices by type
    @devices_by_type =
      Device.search_as_utf8(filter: "(puavoSchool=#{@school.dn})", scope: :one, attributes: ['puavoDeviceType'])
        .collect { |_, d| d['puavoDeviceType'] }
        .flatten
        .tally
        .transform_keys { |k| t("host.types.#{k}") }

    # Count school members by type
    @members_by_type =
      User.search_as_utf8(filter: "(puavoSchool=#{@school.dn})", scope: :one, attributes: ['puavoEduPersonAffiliation'])
          .collect { |_, u| u['puavoEduPersonAffiliation'] }
          .flatten
          .tally

    # Get extra timestamps from LDAP operational attributes
    timestamps = School.search_as_utf8(
      filter: "(puavoId=#{@school.id})",
      attributes: %w[createTimestamp modifyTimestamp]
    )[0][1]

    @created = Puavo::Helpers.ldap_time_string_to_utc_time(timestamps['createTimestamp'])
    @modified = Puavo::Helpers.ldap_time_string_to_utc_time(timestamps['modifyTimestamp'])

    # Known image release names
    @releases = get_releases

    make_puavomenu_preview(@school.puavoMenuData)

    @full_puavoconf = list_all_puavoconf_values(LdapOrganisation.current.puavoConf, @school.puavoConf, nil)

    @can_edit = is_owner? || current_user.has_admin_permission?(:school_edit)

    respond_to do |format|
      format.html # show.html.erb
      format.xml { render xml: @school }
      format.json { render json: @school }
    end
  end

  # GET /schools/:school_id/image
  def image
    @school = School.find(params[:id])

    send_data @school.jpegPhoto, disposition: 'inline', type: 'image/jpeg'
  end

  # GET /schools/new
  # GET /schools/new.xml
  def new
    return if redirected_nonowner_user?

    @school = School.new
    @is_new_school = true

    respond_to do |format|
      format.html # new.html.erb
      format.xml { render xml: @school }
    end
  end

  # GET /schools/1/edit
  def edit
    @school = School.find(params[:id])
    @is_new_school = false

    @releases = get_releases
    @image_filenames_by_release = DevicesHelper.group_image_filenames_by_release(@releases)

    unless is_owner? || current_user.has_admin_permission?(:school_edit)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to school_path(@school)
      return
    end
  end

  # POST /schools
  # POST /schools.xml
  def create
    return if redirected_nonowner_user?

    @school = School.new(school_params)

    respond_to do |format|
      if @school.save
        flash[:notice] = t('flash.added', item: t('activeldap.models.school'))
        format.html { redirect_to(school_path(@school)) }
        format.xml { render xml: @school, status: :created, location: @school }
      else
        flash[:alert] = t('flash.create_failed', model: t('activeldap.models.school').downcase)
        format.html { render action: 'new' }
        format.xml { render xml: @school.errors, status: :unprocessable_entity }
      end
    end
  end

  # PUT /schools/1
  # PUT /schools/1.xml
  def update
    @school = School.find(params[:id])

    unless is_owner? || current_user.has_admin_permission?(:school_edit)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to school_path(@school)
      return
    end

    respond_to do |format|
      if @school.update_attributes(school_params)
        flash[:notice] = t('flash.updated', item: t('activeldap.models.school'))
        format.html { redirect_to(school_path(@school)) }
        format.xml { head :ok }
      else
        flash[:alert] = t('flash.save_failed', model: t('activeldap.models.school'))
        format.html { render action: 'edit' }
        format.xml { render xml: @school.errors, status: :unprocessable_entity }
      end
    end
  end

  # DELETE /schools/1
  # DELETE /schools/1.xml
  def destroy
    return if redirected_nonowner_user?

    @school = School.find(params[:id])

    # Is the school empty?
    can_delete = true

    if @school.members.count > 0 ||
       @school.groups.count > 0 ||
       @school.boot_servers.count > 0 ||
       Device.find(:all, attribute: 'puavoSchool', value: @school.dn).count > 0
      can_delete = false
    end

    if can_delete
      LdapService.find(:all,
                       attribute: 'puavoSchool',
                       value: @school.dn).each do |ldap_service|
        ldap_service.schools = ldap_service.schools.select do |s|
                                 s.dn != @school.dn
                               end
        ldap_service.save!
      end
      # Remove school admins
      User.find(:all, attribute: 'puavoAdminOfSchool', value: @school.dn).each do |user|
        @school.remove_admin(user)
      end
    end

    respond_to do |format|
      if !can_delete
        flash[:alert] = t('flash.school.destroyed_failed')
        format.html { redirect_to(school_path(@school)) }
        format.xml { render xml: @school.errors, status: :unprocessable_entity }
      elsif @school.destroy
        flash[:notice] = t('flash.destroyed', item: t('activeldap.models.school'))
        format.html { redirect_to(schools_url) }
        format.xml { head :ok }
      else
        format.html { render action: 'show' }
        format.xml { render xml: @school.errors, status: :unprocessable_entity }
      end
    end
  end

  # GET /schools/1/admins
  def admins
    return if redirected_nonowner_user?

    # Highlight organisation owners
    @current_owners = owners_set()

    # Make a list of users who are currently admins of this school
    @school = School.find(params[:id])
    @current_admins = []

    @school.user_school_admins.each do |user|
      @current_admins << {
        user: user,
        sort_name: "#{user['givenName']} #{user['sn']}".downcase
      }
    end

    current_admins_dn = @current_admins.collect { |o| o[:user].dn.to_s }.to_set.freeze

    # Then make a list of admin users who aren't yet admining this school
    @available_admins = User.find(:all, attribute: 'puavoEduPersonAffiliation', value: 'admin')
      .reject { |u| current_admins_dn.include?(u.dn.to_s) }
      .collect do |user|
      {
        user: user,
        sort_name: "#{user['givenName']} #{user['sn']}".downcase,
      }
    end

    # Sort both lists alphabetically by name
    @current_admins.sort! { |a, b| a[:sort_name] <=> b[:sort_name] }
    @available_admins.sort! { |a, b| a[:sort_name] <=> b[:sort_name] }

    respond_to do |format|
      format.html # admins.html.erb
    end
  end

  # PUT /schools/1/add_school_admin/1
  def add_school_admin
    return if redirected_nonowner_user?

    @school = School.find(params[:id])
    @user = User.find(params[:user_id])

    respond_to do |format|
      if not Array(@user.puavoEduPersonAffiliation).include?('admin')
        flash[:alert] = t('flash.school.wrong_user_type')
        format.html { redirect_to(admins_school_path(@school)) }
      elsif @school.add_admin(@user)
        flash[:notice] = t('flash.school.school_admin_added', displayName: @user.displayName, school_name: @school.displayName)
        format.html { redirect_to(admins_school_path(@school)) }
      else
        flash[:alert] = t('flash.school.save_failed')
        format.html { redirect_to(admins_school_path(@school)) }
      end
    end
  end

  # PUT /schools/1/remove_school_admin/1
  def remove_school_admin
    return if redirected_nonowner_user?

    @school = School.find(params[:id])
    @user = User.find(params[:user_id])

    @school.remove_admin(@user)

    respond_to do |format|
      flash[:notice] = t('flash.school.school_admin_removed', displayName: @user.displayName, school_name: @school.displayName)
      format.html { redirect_to(admins_school_path(@school)) }
    end
  end

  # GET /schools/1/wlan
  def wlan
    @school = School.find(params[:id])
    @organisation_networks = list_organisation_networks

    unless can_edit_wlans?
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to school_path(current_user.primary_school)
      return
    end

    respond_to do |format|
      format.html
    end
  end

  # PUT /schools/1/wlan/update
  def wlan_update
    @school = School.find(params[:id])
    @organisation_networks = list_organisation_networks

    unless can_edit_wlans?
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to school_path(current_user.primary_school)
      return
    end

    @school.update_wlan_attributes(params)
    @school.puavoWlanChannel = params[:school][:puavoWlanChannel]

    respond_to do |format|
      if @school.save
        flash[:notice] = t('flash.wlan_updated')
        format.html { redirect_to(wlan_school_path) }
      else
        flash[:alert] = t('flash.wlan_save_failed', error: @school.errors['puavoWlanSSID'].first)
        format.html { render action: 'wlan' }
      end
    end
  end

  def edit_puavomenu
    @school = School.find(params[:id])

    unless @pme_enabled
      flash[:error] = 'Puavomenu Editor has not been enabled in this organisation'
      return redirect_to(school_path(@school))
    end

    @pme_mode = :school

    @menudata = load_menudata(@school.puavoMenuData)
    @conditions = get_conditions

    respond_to do |format|
      format.html { render 'puavomenu_editor/puavomenu_editor' }
    end
  end

  def save_puavomenu
    save_menudata do |menudata, response|
      @school = School.find(params[:id])

      @school.puavoMenuData = menudata.to_json
      @school.save!

      response[:redirect] = school_puavomenu_path(@school)
    end
  end

  def clear_puavomenu
    @school = School.find(params[:id])
    @school.puavoMenuData = nil
    @school.save!

    flash[:notice] = t('flash.puavomenu_editor.cleared')
    redirect_to(school_path(@school))
  end

  private

  def school_params
    s = params.require(:school).permit(
      :displayName,
      :cn,
      :puavoSchoolCode,
      :puavoSchoolOID,
      :puavoNamePrefix,
      :puavoSchoolHomePageURL,
      :description,
      :puavoNotes,
      :telephoneNumber,
      :facsimileTelephoneNumber,
      :l,
      :street,
      :postOfficeBox,
      :postalAddress,
      :postalCode,
      :st,
      :puavoLocale,
      :puavoTimezone,
      :image,
      :puavoExternalId,
      :puavoAllowGuest,
      :puavoPersonalDevice,
      :puavoAutomaticImageUpdates,
      :puavoDeviceImage,
      :puavoTag,
      :puavoConf,
      :puavoDeviceAutoPowerOffMode,
      :puavoDeviceOnHour,
      :puavoDeviceOffHour,
      :puavoBillingInfo=>[],
      :puavoImageSeriesSourceURL=>[],
      :fs=>[],
      :path=>[],
      :mountpoint=>[],
      :options=>[]
    ).to_hash

    # Deduplicate arrays (LDAP does not like duplicate entries)
    s['puavoTag'] = s['puavoTag'].split.uniq.join(' ') if s.include?('puavoTag')
    s['puavoBillingInfo'].uniq! if s.include?('puavoBillingInfo')
    s['puavoImageSeriesSourceURL'].uniq! if s.include?('puavoImageSeriesSourceURL')

    # Ensure there are no stray whitespaces in these
    s['displayName'].strip! if s.include?('displayName')
    s['cn'].strip! if s.include?('cn')

    clean_image_name(s)
    clear_puavoconf(s)

    s
  end

  # Make a sorted list of organisation-level wireless networks. They're stored as LDAP arrays of JSON.
  def list_organisation_networks
    networks = LdapOrganisation.current.puavoWlanSSID
    return [] unless networks

    Array(networks)
      .map { |n| JSON.parse(n) }
      .sort { |a, b| a['ssid'].downcase <=> b['ssid'].downcase }
  end

  # Checks if the current user can edit school WLANs
  def can_edit_wlans?
    return true if is_owner?

    return false unless current_user.has_admin_permission?(:school_edit_wlan)

    return false unless Array(current_user.puavoAdminOfSchool || []).collect { |dn| dn.rdns[0]['puavoId'].to_i }.include?(@school.id.to_i)

    return true
  end
end
