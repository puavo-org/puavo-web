require 'set'
require 'fileutils'
require 'devices_helper'    # Need clear_device_primary_user
require 'groups_helper'     # For listing user groups in user tables

class UsersController < ApplicationController
  include Puavo::Integrations
  include Puavo::UsersShared
  include Puavo::Password

  # GET /:school_id/users
  # GET /:school_id/users.xml
  def index
    if test_environment? || ['application/json', 'application/xml'].include?(request.format)
      old_legacy_users_index
    else
      new_cool_users_index
    end
  end

  # Old "legacy" index used during tests
  def old_legacy_users_index
    if @school
      filter = "(puavoSchool=#{@school.dn})"
    end
    attributes = ['sn', 'givenName', 'uid', 'puavoEduPersonAffiliation', 'puavoId',
                  'puavoSchool',
                  'telephoneNumber',
                  'displayName',
                  'gidNumber',
                  'mail',
                  'sambaSID',
                  'uidNumber',
                  'loginShell',
                  'puavoAdminOfSchool',
                  'sambaPrimaryGroupSID',
                  'puavoRemovalRequestTime',
                  'puavoDoNotDelete',
                  'puavoLocked',
                  'puavoExternalId']

    @users = User.search_as_utf8( :filter => filter,
                          :scope => :one,
                          :attributes => attributes )

    @users = @users.map do |user|
      # ldap values are always arrays. Convert hash values from arrays by
      # grabbing the first value
      Hash[user.last.map { |k,v| [k, v.first] }]
    end.sort do |a,b|
      (a["sn"].to_s + a["givenName"].to_s).downcase <=> (b["sn"].to_s + b["givenName"].to_s).downcase
    end

    if request.format == 'application/json'
      @users = @users.map{ |u| User.build_hash_for_to_json(u) }
    end

    # These have to be set, because there are tests for the admin rights
    # (don't bother with mass deletion, as that tool is only available
    # through JavaScript and the tests don't run JS)
    @is_owner = is_owner?
    @permit_user_creation = @is_owner || current_user.has_admin_permission?(:create_users)
    @permit_user_deletion = @is_owner || current_user.has_admin_permission?(:delete_users)

    respond_to do |format|
      format.html # index.html.erb
      format.xml  { render :xml => @users }
      format.json { render :json => @users }
    end
  end

  # New AJAX-based index for non-test environments
  def new_cool_users_index
    @is_owner = is_owner?
    @permit_user_creation = @is_owner || current_user.has_admin_permission?(:create_users)
    @permit_user_deletion = @is_owner || current_user.has_admin_permission?(:delete_users)
    @permit_mass_user_deletion = @is_owner || (@permit_user_deletion && current_user.has_admin_permission?(:mass_delete_users))
    @permit_mass_column_clear = @is_owner || current_user.has_admin_permission?(:users_mass_clear_column_contents)

    @permit_user_mass_edit_expiration_times = @is_owner ||
      (current_user.has_admin_permission?(:user_edit_expiration_times) &&
      current_user.has_admin_permission?(:user_mass_edit_expiration_times))

    @permit_user_mass_change_locale = @is_owner || current_user.has_admin_permission?(:user_mass_change_locale)

    @automatic_email_addresses, _ = get_automatic_email_addresses

    # Make a list of all schools in this organisation. Even limited users who can't access all
    # schools must still see their names, so they can be listed in "other schools" lists for
    # users.
    @schools_list = []

    School.all.each do |s|
      @schools_list << {
        id: s.id.to_i,
        dn: s.dn.to_s,
        name: s.displayName,
      }
    end

    # We'll maintain a separate list of schools this user is allowed to access. Unused for owners.
    @allowed_schools = @is_owner ? nil : Array(current_user.puavoAdminOfSchool || []).map(&:to_s).to_set

    # A list of schools where the current user (admin or owner) can move other users to. It can be empty.
    @allowed_destination_schools = []

    @schools_list.each do |s|
      next if !@allowed_schools.nil? && !@allowed_schools.include?(s[:dn])
      next if !@is_organisation && s[:dn] == @school.dn.to_s
      @allowed_destination_schools << s
    end

    # List of systems where user deletions are synchronised
    @synchronised_deletions = {}
    deletions = list_school_synchronised_deletion_systems(@organisation_name, school.id.to_i)

    @current_user_id = current_user.id

    unless deletions.empty?
      @synchronised_deletions[school.id.to_i] = deletions.to_a.sort
    end

    # Birth dates enabled? Both seeing and editing permissions must be enabled.
    dob_enabled = Puavo::Helpers.dob?
    @can_see_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_see_dob))
    @can_edit_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_edit_dob))

    respond_to do |format|
      format.html # index.html.erb
    end
  end

  # AJAX call
  def get_school_users_list
    school_admins = Array(@school.user_school_admins || []).collect { |a| a.dn.to_s }.to_set

    # Make a list of schools
    schools_by_dn = {}

    School.search_as_utf8(filter: '', attributes: ['cn', 'displayName', 'puavoId']).each do |dn, school|
      schools_by_dn[dn] = {
        id: school['puavoId'][0].to_i,
        cn: school['cn'][0],
        name: school['displayName'][0]
      }
    end

    krb_auth_times_by_uid = Kerberos.all_auth_times_by_uid

    # Make a list of all devices with the primary user set. If the viewer is a school admin
    # and the device is in a school they don't have access to, then ACLs will prevent the
    # device search below from seeing the device.
    puavoid_extractor = /puavoId=([^, ]+)/.freeze
    user_devices = {}

    Device.search_as_utf8(
      filter: "(puavoDevicePrimaryUser=*)",
      scope: :one,
      attributes: ['puavoDevicePrimaryUser', 'puavoHostname', 'puavoSchool']
    ).each do |dn, device|
      user_dn = device['puavoDevicePrimaryUser'][0]
      user_devices[user_dn] ||= []

      user_devices[user_dn] << {
        'id' => dn.match(puavoid_extractor)[1].to_i,
        'school_id' => device['puavoSchool'][0].match(puavoid_extractor)[1].to_i,
        'school_dn' => device['puavoSchool'][0],
        'hostname' => device['puavoHostname'][0],
      }
    end

    # For listing user groups. Only link to schools the current user can see (if not an owner)
    if is_owner?
      accessible_schools = Set.new
    else
      accessible_schools = Array(current_user.puavoAdminOfSchool || []).map(&:to_s).to_set.freeze
    end

    groups, group_members = GroupsHelper.load_group_member_lists(schools_by_dn, accessible_schools)

    render json: {
      users: User.search_as_utf8(filter: "(puavoSchool=#{@school.dn})", scope: :one, attributes: UsersHelper.users_raw_query_attributes),
      schools: schools_by_dn,
      school_admins: list_school_admins(),
      owners: owners_set(),
      devices: user_devices,
      groups: groups,
      group_members: group_members,
      krb_auth_times: krb_auth_times_by_uid,
    }
  end

  # GET /:school_id/users/1/image
  def image
    @user = User.find(params[:id])

    send_data @user.jpegPhoto, :disposition => 'inline', :type => "image/jpeg"
  end

  # GET /:school_id/users/1
  # GET /:school_id/users/1.xml
  def show
    @user = get_user(params[:id])
    return if @user.nil?

    # Get extra timestamps from LDAP operational attributes
    timestamps = User.search_as_utf8(
      filter: "(puavoId=#{@user.id})",
      attributes: %w[createTimestamp modifyTimestamp authTimestamp]
    )[0][1]

    @authenticated = Puavo::Helpers.ldap_time_string_to_utc_time(timestamps['authTimestamp']) if timestamps['authTimestamp']
    @created = Puavo::Helpers.ldap_time_string_to_utc_time(timestamps['createTimestamp'])
    @modified = Puavo::Helpers.ldap_time_string_to_utc_time(timestamps['modifyTimestamp'])

    @user.kerberos_last_successful_auth \
      = @user.kerberos_last_successful_auth_utc ? @user.kerberos_last_successful_auth_utc : nil

    # Is the user an organisation owner?
    @user_is_owner = owners_set().include?(@user.dn.to_s)

    # Is the viewer an organisation owner?
    @viewer_is_an_owner = is_owner?
    viewer_is_admin_in = Array(current_user.puavoAdminOfSchool || []).map(&:to_s).to_set

    # Is the user viewing their own page?
    @is_own_page = @user.dn.to_s == current_user.dn.to_s

    # List schools where this user is an admin in
    @admin_in_schools = []

    Array(@user.puavoAdminOfSchool || []).each do |dn|
      begin
        school = School.find(dn)
      rescue StandardError => e
        school = nil
      end

      @admin_in_schools << {
        valid: !school.nil?,
        dn: dn,
        name: school.nil? ? '' : school.displayName,
      }
    end

    @admin_in_schools.sort! { |a, b| a[:name].downcase <=> b[:name].downcase }

    # If the user is a member in more than one school, list them all in alphabetical order
    primary_school = @user.primary_school
    @primary_school_dn = primary_school.dn

    if Array(@user.school).count > 1
      @user_schools = Array(@user.school).sort{ |a, b| a.displayName.downcase <=> b.displayName.downcase }
    else
      @user_schools = []
    end

    # List of systems where user deletions are synchronised. We only care about synchronised
    # deletions in the primary school. Multi-school sync deletions will be implemented later...
    school_id = primary_school.id.to_i
    @synchronised_deletions = {}
    deletions = list_school_synchronised_deletion_systems(@organisation_name, school_id)

    unless deletions.empty?
      @synchronised_deletions[school_id] = deletions.to_a.sort
    end

    # find the user's devices
    @user_devices = Device.find(:all,
                                attribute: 'puavoDevicePrimaryUser',
                                value: @user.dn.to_s)

    # group user's groups by school
    by_school_hash = {}

    Array(@user.groups || []).each do |group|
      unless by_school_hash.include?(group.school.dn)
        by_school_hash[group.school.dn] = {
          school: group.school,
          accessible: @viewer_is_an_owner ? true : viewer_is_admin_in.include?(group.school.dn.to_s),
          groups: []
        }
      end

      by_school_hash[group.school.dn][:groups] << group
    end

    # flatten the hash and sort the schools by name
    @user_groups = []

    by_school_hash.each { |_, data| @user_groups << data }
    @user_groups.sort! { |a, b| a[:school].displayName.downcase <=> b[:school].displayName.downcase }

    # then sort the per-school group lists by name
    @user_groups.each do |data|
      data[:groups].sort! { |a, b| a.displayName.downcase <=> b.displayName.downcase }
    end

    @own_page = current_user.id == @user.id

    @permit_user_deletion = @viewer_is_an_owner || current_user.has_admin_permission?(:delete_users)

    @permit_edit_expiration_times = @viewer_is_an_owner ||
      current_user.has_admin_permission?(:user_edit_expiration_times)

    # External data fields
    @mpass_materials_charge = nil

    if @user.puavoExternalData
      begin
        ed = JSON.parse(@user.puavoExternalData)

        if @user.puavoEduPersonAffiliation.include?('student')
          @mpass_materials_charge = ed.fetch('materials_charge', nil)
        end
      rescue StandardError
      end
    end

    # What extra permissions have been granted for this user?
    @admin_permissions = []
    @teacher_permissions = []

    @is_admin = false
    @is_teacher = false

    unless @user_is_owner
      roles = Array(@user.puavoEduPersonAffiliation || [])

      if roles.include?('admin')
        User::ADMIN_PERMISSIONS.each do |permission|
          if @user.has_admin_permission?(permission)
            @admin_permissions << permission
          end

          @is_admin = true
        end
      elsif roles.include?('teacher')
        User::TEACHER_PERMISSIONS.each do |permission|
          if @user.has_teacher_permission?(permission)
            @teacher_permissions << permission
          end
        end

        @is_teacher = true
      end
    end

    # Does this organisation have any SSO sessions enabled? We don't care what services
    # they're enabled for, as long as there's at least one.
    organisation = Puavo::Organisation.find(LdapOrganisation.current.cn)
    @have_sso_sessions = organisation && !organisation.value_by_key('enable_sso_sessions_in').nil?

    # Look up verified email addresses
    @verified_addresses = Array(@user.puavoVerifiedEmail || []).to_set.freeze
    @emails = []

    Array(@user.mail || []).each do |addr|
      parts = []

      parts << 'verified' if @verified_addresses.include?(addr)
      parts << 'primary' if @user.puavoPrimaryEmail == addr

      @emails << [addr, parts]
    end

    # Highlight invalid license data
    @licenses_ok = true
    @licenses = nil

    # Is ffsend configured and we can reset the user's password?
    ffsend_binary = Puavo::CONFIG.fetch('password_management', {}).fetch('ffsend_binary', nil)
    ffsend_host = Puavo::CONFIG.fetch('password_management', {}).fetch('ffsend_host', nil)
    @can_set_random_password = ffsend_binary && ffsend_host && File.exist?(ffsend_binary) && File.executable?(ffsend_binary)

    begin
      @licenses = JSON.parse(@user.puavoLicenses) if @user.puavoLicenses
    rescue StandardError => e
      @licenses_ok = false
      @licenses = @user.puavoLicenses.to_s
    end

    # Citrix licensing data
    @citrix_license = @user.puavoCitrixId.nil? ? nil : JSON.parse(@user.puavoCitrixId)

    # Birth dates enabled?
    @can_see_dob = Puavo::Helpers.dob? && (@viewer_is_an_owner || current_user.has_admin_permission?(:user_see_dob))

    respond_to do |format|
      format.html # show.html.erb
      format.xml  { render :xml => @user }
      # FIXME, remove user key?
      format.json  { render :json => @user  }
    end
  end

  def setup_integrations_for_form(school, is_new_user)
    @is_admin_school = school.displayName == 'Administration'
    @have_primus = false
    @have_gsuite = false
    @pw_warning = :none
    @needs_password_validator = false

    unless @is_admin_school
      # Administration schools NEVER show/have any integrations, even if someone
      # defines them.
      @have_primus = school_has_integration?(@organisation_name, school.id, 'primus')
      @have_gsuite = school_has_integration?(@organisation_name, school.id, 'gsuite')

      if school_has_sync_actions_for?(@organisation_name, school.id, :change_password)
        if is_new_user
          @pw_warning = :new
        else
          @pw_warning = :edit
        end
      end
    end

  end

  # GET /:school_id/users/new
  # GET /:school_id/users/new.xml
  def new
    unless is_owner? || current_user.has_admin_permission?(:create_users)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to users_path
      return
    end

    @user = User.new
    @groups = @school.groups

    @edu_person_affiliation = @user.puavoEduPersonAffiliation || []

    @automatic_email_addresses, @automatic_email_domain = get_automatic_email_addresses

    @permit_edit_expiration_times = current_user.organisation_owner? ||
      current_user.has_admin_permission?(:user_edit_expiration_times)

    @is_new_user = true
    setup_integrations_for_form(@school, true)

    get_group_list

    # Birth dates enabled? Both seeing and editing permissions must be enabled.
    dob_enabled = Puavo::Helpers.dob?
    @can_see_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_see_dob))
    @can_edit_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_edit_dob))

    respond_to do |format|
      format.html # new.html.erb
      format.xml  { render :xml => @user }
    end
  end

  # GET /:school_id/users/1/edit
  def edit
    @user = get_user(params[:id])
    return if @user.nil?

    @edu_person_affiliation = @user.puavoEduPersonAffiliation || []

    @automatic_email_addresses, @automatic_email_domain = get_automatic_email_addresses

    @permit_edit_expiration_times = current_user.organisation_owner? ||
      current_user.has_admin_permission?(:user_edit_expiration_times)

    @is_new_user = false
    setup_integrations_for_form(@school, false)

    get_group_list

    # Birth dates enabled? Both seeing and editing permissions must be enabled.
    dob_enabled = Puavo::Helpers.dob?
    @can_see_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_see_dob))
    @can_edit_dob = dob_enabled && (@is_owner || current_user.has_admin_permission?(:user_edit_dob))
  end

  # POST /:school_id/users
  # POST /:school_id/users.xml
  def create
    unless is_owner? || current_user.has_admin_permission?(:create_users)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to users_path
      return
    end

    @user = User.new(user_params)

    # Convert the initial expiration time value into a proper timestamp, if its present and the current
    # user has been permitted to edit it. The expiration time is submitted as a unixtime, so it must be
    # manually converted. The attribute in the parameters is not puavoEduPersonAccountExpirationTime,
    # but "expirationTime" due to HTML inputs being so poorly implemented we can't use the value as-is.
    # This also means we can't "permit" the parameter in user_params(), and Rails' automagic will break.
    if is_owner? || current_user.has_admin_permission?(:user_edit_expiration_times)
      if params.include?(:expirationValue) && !params[:expirationValue].empty?
        @user.puavoEduPersonAccountExpirationTime = Time.at(params[:expirationValue].to_i)
      end
    else
      # Ensure this really stays nil
      @user.puavoEduPersonAccountExpirationTime = nil
    end

    @groups = @school.groups

    # Automatically generate the email address
    @automatic_email_addresses, @automatic_email_domain = get_automatic_email_addresses

    if @automatic_email_addresses
      @user.mail = "#{@user.uid.strip}@#{@automatic_email_domain}"
    end

    # TODO: should we use the filtered hash returned by "user_params" here
    # instead of modifying the raw unfiltered "params" object?
    params[:user][:puavoEduPersonAffiliation] ||= []
    @edu_person_affiliation = params[:user][:puavoEduPersonAffiliation]

    @user.puavoSchool = @school.dn
    @user.puavoEduPersonPrimarySchool = @school.dn

    @is_new_user = true
    setup_integrations_for_form(@school, true)

    respond_to do |format|
      begin
        unless @user.save
          raise UserError, I18n.t('flash.user.create_failed')
        end

        # Add to groups
        if params.include?(:groups)
          update_user_groups(@user, params[:groups])
        end

        flash[:notice] = t('flash.added', :item => t('activeldap.models.user'))

        format.html { redirect_to( user_path(@school, @user) ) }
        format.json { render :json => nil }
      rescue UserError => e
        logger.info "Create user, Exception: " + e.to_s
        get_group_list
        error_message_and_render(format, 'new', e.message)
      rescue ActiveLdap::LdapError::ConstraintViolation => cve
        message = cve.to_s

        # The message looks like "non-unique attributes found with (|(uid=XXX))"
        # where "XXX" is the username.
        if message.include?('non-unique attributes found with') && message.include?('(uid=')
          # This username is a duplicate, but the other user is in a school the current
          # user (probably an admin) cannot access, so we cannot format a proper error
          # message automatically. Perhaps this could be fixed by creatively using LDAP
          # ACLs, I don't know. For now, we need this hack.

          @user.errors.add :uid, I18n.t('activeldap.errors.messages.taken',
                                          attribute: I18n.t('activeldap.attributes.user.uid'))

          get_group_list
          error_message_and_render(format, 'new', I18n.t('flash.user.create_failed'))
        else
          # We're still dealing with a duplicate value, but due to ACLs, we cannot determine
          # which attribute causes it. The exception message only contains "Constraint violation"
          # and nothing else. This problem is very annoying to debug, becuse it does not happen
          # in puavo-standalone, it can only be tested in production. The error message dislayed
          # in this case is very vague, because we really do not know what causes the problem.
          # So this is the best we can do for now.
          get_group_list
          error_message_and_render(format, 'new', I18n.t('flash.user.create_failed_unknown_duplicate_attribute'))
        end
      end
    end
  end

  # PUT /:school_id/users/1
  # PUT /:school_id/users/1.xml
  def update
    @user = get_user(params[:id])
    return if @user.nil?

    @groups = @school.groups

    params[:user][:puavoEduPersonAffiliation] ||= []
    @edu_person_affiliation = params[:user][:puavoEduPersonAffiliation]

    @is_new_user = false
    setup_integrations_for_form(@school, false)

    if @user.puavoDoNotDelete && params[:user].include?('puavoLocked')
      # Undeletable users cannot be locked, ever
      params[:user]['puavoLocked'] = false
    end

    respond_to do |format|
      begin

        if current_user.id == @user.id &&
           params[:user].include?('puavoLocked') &&
           params[:user]['puavoLocked'] == '1'
          raise UserError, I18n.t('flash.user.you_cant_lock_yourself')
        end

        # Detect admin role changes
        was_admin = @user.puavoEduPersonAffiliation.include?("admin")
        is_admin = @edu_person_affiliation.include?("admin")

        if was_admin && !is_admin
          # This user used to be an admin. If they were a school admin or an organisation owner
          # we must remove them from those lists.

          # Remove from owners
          if owners_set().include?(@user.dn.to_s)
            begin
              LdapOrganisation.current.remove_owner(@user)
            rescue StandardError => e
              logger.error e
              raise UserError, I18n.t('flash.user.save_failed_organsation_owner_removal')
            end
          end

          # Remove from school admins
          list_school_admins().each do |school_dn, admins|
            next unless admins.include?(@user.dn.to_s)

            begin
              School.find(school_dn).remove_admin(@user)
            rescue StandardError => e
              raise UserError, I18n.t('flash.user.save_failed_school_admin_removal')
            end
          end

          # Clear admin permissions
          @user.puavoAdminPermissions = nil
        end

        up = user_params()

        # Automatically update the email address. We have to manipulate the user_params
        # array, because the actual update logic happens inside @user.update_attributes()
        # and we can't easily change it (the base method comes from the activeldap gem).
        # So instead simulate the email address field being edited.
        @automatic_email_addresses, @automatic_email_domain = get_automatic_email_addresses

        if @automatic_email_addresses
          up['mail'] = ["#{up['uid'].strip}@#{@automatic_email_domain}"]
        else
          removed = Array(@user.puavoVerifiedEmail) - up['mail']

          unless removed.empty?
            # One or more verified addresses are missing. Put them back;
            # they're not supposed to be removed.
            up['mail'] += removed
          end

          # Clean up the address array in the same way puavo-rest does it
          up['mail'] = up['mail']
            .compact                  # remove nil values
            .map { |e| e.strip }      # remove trailing and leading whitespace
            .reject { |e| e.empty? }  # remove completely empty strings
            .uniq                     # remove duplicates
        end

        if is_owner? || current_user.has_admin_permission?(:user_edit_expiration_times)
          # Wrangle with the same problem as in create(). The expiration time is must be separately
          # converted due to HTML inputs' inability to deal with it.
          if params.include?(:expirationValue)
            unless params[:expirationValue].empty?
              # Set
              up['puavoEduPersonAccountExpirationTime'] = Time.at(params[:expirationValue].to_i)
            else
              # The expiration time was cleared, or it was never set
              up['puavoEduPersonAccountExpirationTime'] = nil
            end
          end
        end

        # If the user cannot be deleted, their account cannot expire either. Force this to nil.
        # This is done even if the current user has no permission to edit expiration times.
        if @user.puavoDoNotDelete
          up['puavoEduPersonAccountExpirationTime'] = nil
        end

        unless @user.update_attributes(up)
          raise UserError, I18n.t('flash.user.save_failed')
        end

        # Update all group associations
        update_user_groups(@user, params[:groups] || [])

        # Save new password to session otherwise next request does not work
        if session[:dn] == @user.dn
          unless params[:user][:new_password].nil? || params[:user][:new_password].empty?
            session[:password_plaintext] = params[:user][:new_password]
          end
        end
        flash[:notice] = t('flash.updated', :item => t('activeldap.models.user'))
        format.html { redirect_to( user_path(@school,@user) ) }
      rescue UserError => e
        get_group_list
        error_message_and_render(format, 'edit',  e.message)
      rescue ActiveLdap::LdapError::ConstraintViolation => cve
        message = cve.to_s

        # See the exception handling in user creation for explanation
        if message.include?('non-unique attributes found with') && message.include?('(uid=')
          @user.errors.add :uid, I18n.t('activeldap.errors.messages.taken',
                                          attribute: I18n.t('activeldap.attributes.user.uid'))

          get_group_list
          error_message_and_render(format, 'edit', I18n.t('flash.user.save_failed'))
        else
          get_group_list
          error_message_and_render(format, 'edit', I18n.t('flash.user.save_failed_unknown_duplicate_attribute'))
        end
      end
    end
  end

  # DELETE /:school_id/users/1
  # DELETE /:school_id/users/1.xml
  def destroy
    # Can't use redirected_nonowner_user? here because we must allow school admins
    # to get here too if it has been explicitly allowed
    unless is_owner? || current_user.has_admin_permission?(:delete_users)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to users_path
      return
    end

    @user = get_user(params[:id])
    return if @user.nil?

    if current_user.id == @user.id
      flash[:alert] = t('flash.user.cant_delete_yourself')
    elsif @user.puavoDoNotDelete
      flash[:alert] = t('flash.user_deletion_prevented')
    else
      # Remove the user from external systems first
      status, message = delete_user_from_external_systems(@user)

      unless status
        # failed, stop here
        flash[:alert] = message
        redirect_to(users_url)
        return
      end

      if @user.puavoEduPersonAffiliation && @user.puavoEduPersonAffiliation.include?('admin')
        # If an admin user is also an organisation owner, remove the ownership
        # automatically before deletion
        if owners_set().include?(@user.dn.to_s)
          unless LdapOrganisation.current.remove_owner(@user)
            flash[:alert] = t('flash.organisation_ownership_not_removed')
          else
            # TODO: Show a flash message when ownership is removed. First we need to
            # support multiple flash messages of the same type...
            #flash[:notice] = t('flash.organisation_ownership_removed')
          end
        end

        # Remove from school admins
        list_school_admins().each do |school_dn, admins|
          next unless admins.include?(@user.dn.to_s)

          begin
            School.find(school_dn).find(school_dn).remove_admin(@user)
          rescue StandardError => e
            flash[:alert] = I18n.t('flash.user.delete_admin_removal_failed')
            return redirect_to(user_path(@school, @user))
          end
        end
      end

      # LDAP is not a relational database, so if this user was the primary user of any devices,
      # we must manually break those connections.
      begin
        DevicesHelper.clear_device_primary_user(@user.dn)
      rescue StandardError => e
        # At least one device failed, CANCEL the opeation to avoid dangling references
        logger.info("Failed to clear the primary user of a device: #{e}")
        flash[:alert] = t('flash.device_primary_user_removal_failed')
        redirect_to(user_path(@school, @user))
        return
      end

      if @user.destroy
        flash[:notice] = t('flash.destroyed', :item => t('activeldap.models.user'))
      end
    end

    respond_to do |format|
      format.html { redirect_to(users_url) }
      format.xml  { head :ok }
    end
  end

  def set_random_password
    @user = get_user(params[:id])
    return if @user.nil?

    request_id = generate_synchronous_call_id()
    org_id = LdapOrganisation.current.cn

    temp_name = "/tmp/#{SecureRandom.uuid}.pdf"
    logger.info "[#{request_id}] Resetting the password for user #{@user.uid.inspect} in organisation #{org_id.inspect}; temp file=#{temp_name.inspect}"

    # Verify ffsend exists on the server
    ffsend_binary = Puavo::CONFIG.fetch('password_management', {}).fetch('ffsend_binary', nil)
    ffsend_host = Puavo::CONFIG.fetch('password_management', {}).fetch('ffsend_host', nil)

    unless ffsend_binary && ffsend_host
      logger.error("[#{request_id}] ffsend not installed/configured! (missing ffsend_binary and/or ffsend_host in puavo_web.yml)")
      flash[:alert] = I18n.t('flash.user.random_password_reset_failed', request_id: request_id)
      return redirect_to(user_path(@school, @user))
    end

    unless File.exist?(ffsend_binary) && File.executable?(ffsend_binary)
      logger.error("[#{request_id}] ffsend binary #{ffsend_binary.inspect} either doesn't exist or it isn't executable")
      flash[:alert] = I18n.t('flash.user.random_password_reset_failed', request_id: request_id)
      return redirect_to(user_path(@school, @user))
    end

    new_password = 'adefghijlmnopqrtuvwxyz023456789'.split('').sample(10).join

    # Generate the PDF first
    begin
      pdf = Prawn::Document.new(skip_page_creation: true, page_size: 'A4')
      Prawn::Fonts::AFM.hide_m17n_warning = true

      pdf.start_new_page()
      pdf.font('Courier')
      pdf.font_size(24)
      pdf.draw_text(new_password, at: pdf.bounds.top_left)

      File.binwrite(temp_name, pdf.render)
    rescue StandardError => e
      FileUtils.rm_f(temp_name)
      logger.error("[#{request_id}] Failed to generate the new password PDF: #{e}")
      flash[:alert] = I18n.t('flash.user.random_password_reset_failed', request_id: request_id)
      return redirect_to(user_path(@school, @user))
    end

    # Actually change the password
    begin
      @user.new_password = new_password
      @user.change_password
    rescue StandardError => e
      FileUtils.rm_f(temp_name)
      logger.error("[#{request_id}] Failed to save user after the password was changed: #{e}")
      flash[:alert] = I18n.t('flash.user.random_password_reset_failed', request_id: request_id)
      return redirect_to(user_path(@school, @user))
    end

    # Upload the PDF to the preconfigured send service
    stdout, stderr, status = Open3.capture3(ffsend_binary, 'u', '--host', ffsend_host, '--download-limit', '1', '--expiry-time', '3600', temp_name)
    FileUtils.rm_f(temp_name)

    if status.exitstatus != 0
      logger.error("[#{request_id}] Failed to upload the password PDF: status=#{status.exitstatus}, stdout=#{stdout.inspect}, stderr=#{stderr.inspect}")
      flash[:alert] = I18n.t('flash.user.random_password_reset_failed', request_id: request_id)
      return redirect_to(user_path(@school, @user))
    end

    url = stdout.strip
    flash[:notice] = t('flash.user.random_password_reset_success', url: url)

    respond_to do |format|
      format.html { redirect_to(user_path(@school, @user)) }
    end
  end

  def request_password_reset
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    request_id = generate_synchronous_call_id()

    if @user.mail.nil? || @user.mail.empty?
      flash[:alert] = t('flash.user.reset_failed_no_emails', request_id: request_id)
    else
      if @user.puavoPrimaryEmail
        address = @user.puavoPrimaryEmail
      else
        address = Array(@user.mail).first
      end

      begin
        logger.info("[#{request_id}] Sending a password reset email for user \"#{@user.uid}\" (#{@user.dn.to_s}) to address \"#{address}\"")
        ret = Puavo::Password::send_password_reset_mail(logger, LdapOrganisation.first.puavoDomain, Puavo::Password::password_management_host, locale, request_id, address)

        case ret
          when :ok
            flash[:notice] = t('flash.user.reset_email_sent')

          when :user_not_found
            flash[:alert] = t('flash.user.reset_failed_user_not_found', request_id: request_id)

          when :link_already_sent
            flash[:alert] = t('flash.user.reset_failed_link_already_sent', request_id: request_id)

          when :link_sending_failed
            flash[:alert] = t('flash.user.reset_failed_link_sending_failed', request_id: request_id)

          when :puavo_rest_call_failed
            flash[:alert] = t('flash.user.reset_failed_puavo_rest_call_failed', request_id: request_id)
        end
      rescue StandardError => e
        logger.error("[#{request_id}] Password reset failed: #{e}")
        flash[:alert] = t('flash.user.reset_failed_generic', request_id: request_id)
      end
    end

    respond_to do |format|
      format.html { redirect_to(user_path(@school, @user)) }
    end
  end

  def reset_sso_session
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    @user.reset_sso_session
    flash[:notice] = t('flash.user.sso_session_gone')

    respond_to do |format|
      format.html { redirect_to(user_path(@school, @user)) }
    end
  end

  def change_schools
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    @primary_school = @user.primary_school
    @primary_school_dn = @primary_school.dn

    @current_schools = []
    current_dns = Set.new

    # TODO: reuse the user.school array here instead of finding new instances?
    Array(@user.puavoSchool).each do |dn|
      s = School.find(dn)
      @current_schools << s
      current_dns << s.dn.to_s
    end

    @available_schools = School.all.reject{ |s| current_dns.include?(s.dn.to_s) }

    @admin_in_schools = Array(@user.puavoAdminOfSchool).map{ |dn| dn.to_s }.to_set

    # As the underlying (LDAP) arrays have no order (that we can trust), we can sort
    # these nicely. The only thing that matters is the primary school's DN.
    @current_schools.sort!{ |a, b| a.displayName.downcase <=> b.displayName.downcase }
    @available_schools.sort!{ |a, b| a.displayName.downcase <=> b.displayName.downcase }
  end

  def add_to_school
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    begin
      unless @user.puavoEduPersonPrimarySchool
        # This user has currently one school (at least we hope so!), so
        # make it the primary school before adding another school
        @user.puavoEduPersonPrimarySchool = @user.primary_school.dn
      end

      @target = School.find(params[:school])
      @user.puavoSchool = Array(@user.puavoSchool) + [@target.dn]
      @user.save!

      flash[:notice] = t('flash.user.added_to_school', name: @target.displayName)
    rescue StandardError => e
      logger.error(e)
      flash[:alert] = t('flash.user.school_adding_failed')
    end

    redirect_to(change_schools_path(@user.primary_school, @user))
  end

  def remove_from_school
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    begin
      @target = School.find(params[:school])

      if @user.puavoEduPersonPrimarySchool == @target.dn
        # The UI won't let you do this, but let's check for it anyway before creating a disaster
        flash[:alert] = t('flash.user.cannot_remove_primary_school')
        redirect_to(change_schools_path(@user.primary_school, @user))
        return
      end

      Puavo::UsersShared::remove_user_from_school(@user, @target)

      flash[:notice] = t('flash.user.removed_from_school', name: @target.displayName)
    rescue StandardError => e
      logger.error(e)
      flash[:alert] = t('flash.user.school_removing_failed')
    end

    redirect_to(change_schools_path(@user.primary_school, @user))
  end

  def set_primary_school
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    begin
      @target = School.find(params[:school])

      # This can only be done if the user already is in the target school.
      # The UI won't let you do this, but let's verify it.
      unless Array(@user.puavoSchool).include?(@target.dn)
        flash[:alert] = t('flash.user.invalid_primary_school', name: @target.displayName)
        redirect_to(change_schools_path(@user.primary_school, @user))
        return
      end

      @user.puavoEduPersonPrimarySchool = @target.dn
      @user.save!

      flash[:notice] = t('flash.user.primary_school_changed', name: @target.displayName)
    rescue StandardError => e
      logger.error(e)
      flash[:alert] = t('flash.user.primary_school_change_failed')
    end

    redirect_to(change_schools_path(@user.primary_school, @user))
  end

  def add_and_set_primary_school
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    begin
      @target = School.find(params[:school])

      schools = Array(@user.puavoSchool.dup)
      schools << @target.dn
      @user.puavoSchool = (schools.count == 1) ? schools[0] : schools
      @user.puavoEduPersonPrimarySchool = @target.dn
      @user.save!

      flash[:notice] = t('flash.user.primary_school_added_and_changed', name: @target.displayName)
    rescue StandardError => e
      logger.error(e)
      flash[:alert] = t('flash.user.primary_school_add_and_change_failed')
    end

    redirect_to(change_schools_path(@user.primary_school, @user))
  end

  def move_to_school
    return if redirected_nonowner_user?

    @user = get_user(params[:id])
    return if @user.nil?

    begin
      @previous = @user.primary_school
      @target = School.find(params[:school])

      # Remove school admin associations if needed
      Array(@user.puavoAdminOfSchool).each do |dn|
        if dn.to_s == @previous.dn.to_s
          @user.puavoAdminOfSchool = Array(@user.puavoAdminOfSchool).reject{ |dn| dn.to_s == @previous.dn.to_s }
          @previous.puavoSchoolAdmin = Array(@previous.puavoSchoolAdmin).reject{ |dn| dn.to_s == @user.dn.to_s }
          @previous.save!
          break
        end
      end

      # This change must be done in two steps. Something somewhere gets cached and the
      # school won't change and @user.save! will fail if we do everything in one step.
      # Or maybe I was just doing it incorrectly?

      # Add the new school
      schools = Array(@user.puavoSchool.dup)
      schools << @target.dn
      @user.puavoSchool = (schools.count == 1) ? schools[0] : schools
      @user.save!

      # Then swap the primary school and remove the old school
      @user = get_user(params[:id])
      @user.puavoSchool = @target.dn
      @user.puavoEduPersonPrimarySchool = @target.dn
      @user.save!

      # The system appears to automatically add the user's UID and DN to the relevant arrays,
      # but it won't *remove* them
      begin
        LdapBase.ldap_modify_operation(@previous.dn, :delete, [{ "member" => [@user.dn.to_s] }])
      rescue ActiveLdap::LdapError::NoSuchAttribute
      end

      begin
        LdapBase.ldap_modify_operation(@previous.dn, :delete, [{ "memberUid" => [@user.uid.to_s] }])
      rescue ActiveLdap::LdapError::NoSuchAttribute
      end

      flash[:notice] = t('flash.user.user_moved_to_school', name: @target.displayName)
    rescue StandardError => e
      logger.error(e)
      flash[:alert] = t('flash.user.school_moving_failed')
    end

    redirect_to(change_schools_path(@user.primary_school, @user))
  end

  def username_redirect
    user = User.find(:first, attribute: 'uid', value: params['username'])
    if user.nil?
      return render :plain => "Unknown user #{ ActionController::Base.helpers.sanitize(params["username"]) }", :status => 400
    end
    redirect_to user_path(params['school_id'], user.id)
  end

  # GET /:school_id/users/:id/edit_admin_permissions
  def edit_admin_permissions
    @user = User.find(params[:id])

    unless is_owner?
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to(user_path(@school, @user))
      return
    end

    # Prevent direct URL manipulation
    unless Array(@user.puavoEduPersonAffiliation).include?('admin')
      flash[:alert] = t('flash.user.not_an_admin')
      redirect_to(user_path(@school, @user))
      return
    end

    @current_permissions = Array(@user.puavoAdminPermissions).to_set.freeze

    @user_is_owner = owners_set().include?(@user.dn.to_s)

    # If we come here from the "all organisation admins" page, we'll return there
    @org_admins = params.fetch('org_admins', '') == '1'

    respond_to do |format|
      format.html
    end
  end

  # POST /:school_id/users/:id/edit_admin_permissions
  def save_admin_permissions
    @user = User.find(params[:id])

    begin
      unless is_owner?
        flash[:alert] = t('flash.you_must_be_an_owner')
      else
        # Ensure no incorrect permissions can get through
        permissions = params.fetch('permissions', []).dup

        @user.puavoAdminPermissions = permissions.select { |p| User::ADMIN_PERMISSIONS.include?(p.to_sym) }
        @user.save!

        flash[:notice] = t('flash.user.admin_permissions_updated')
      end
    rescue StandardError => e
      logger.error("Failed to save the admin permissions: #{e}")
      flash[:alert] = t('flash.save_failed')
    end

    if params.fetch('org_admins', '') == 'true'
      redirect_to(all_admins_organisation_path)
    else
      redirect_to(user_path(@school, @user))
    end
  end

  # GET /:school_id/users/:id/edit_teacher_permissions
  def edit_teacher_permissions
    @user = User.find(params[:id])

    unless is_owner?
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to(user_path(@school, @user))
      return
    end

    @current_permissions = Array(@user.puavoTeacherPermissions).to_set.freeze

    respond_to do |format|
      format.html
    end
  end

  # POST /:school_id/users/:id/edit_teacher_permissions
  def save_teacher_permissions
    @user = User.find(params[:id])

    begin
      unless is_owner?
        flash[:alert] = t('flash.you_must_be_an_owner')
      else
        # Ensure no incorrect permissions can get through
        permissions = params.fetch('permissions', []).dup

        @user.puavoTeacherPermissions = permissions.select { |p| User::TEACHER_PERMISSIONS.include?(p.to_sym) }
        @user.save!

        flash[:notice] = t('flash.user.teacher_permissions_updated')
      end
    rescue StandardError => e
      logger.error("Failed to save the teacher permissions: #{e}")
      flash[:alert] = t('flash.save_failed')
    end

    redirect_to(user_path(@school, @user))
  end

  def lock
    @user = User.find(params[:id])

    if current_user.id == @user.id
      flash[:alert] = t('flash.user.you_cant_lock_yourself')
    else
      @user.puavoLocked = true
      @user.save
      flash[:notice] = t('flash.user.locked')
    end

    respond_to do |format|
      format.html { redirect_to(user_path(@school, @user)) }
    end
  end

  def unlock
    @user = User.find(params[:id])

    @user.puavoLocked = false
    @user.save
    flash[:notice] = t('flash.user.unlocked')

    respond_to do |format|
      format.html { redirect_to(user_path(@school, @user)) }
    end
  end

  # Clears the expiration timestamp, if set
  def remove_expiration_time
    @user = User.find(params[:id])

    unless is_owner? || current_user.has_admin_permission?(:user_edit_expiration_times)
      flash[:alert] = t('flash.you_must_be_an_owner')
      redirect_to(user_path(@school, @user))
      return
    end

    if @user.puavoEduPersonAccountExpirationTime
      @user.puavoEduPersonAccountExpirationTime = nil
      @user.save
    end

    flash[:notice] = t('flash.user.expiration_time_removed')

    respond_to do |format|
      format.html { redirect_to( user_path(@school, @user) ) }
    end
  end

  def mark_for_deletion
    @user = User.find(params[:id])

    if current_user.id == @user.id
      flash[:alert] = t('flash.user.cant_mark_yourself_for_deletion')
    elsif @user.puavoDoNotDelete
      flash[:alert] = t('flash.user_deletion_prevented')
    else
      if @user.puavoRemovalRequestTime.nil?
        @user.puavoRemovalRequestTime = Time.now.utc
        @user.puavoLocked = true
        @user.save
        flash[:notice] = t('flash.user.marked_for_deletion')
      else
        flash[:alert] = t('flash.user.already_marked_for_deletion')
      end
    end

    respond_to do |format|
      format.html { redirect_to( user_path(@school, @user) ) }
    end
  end

  def unmark_for_deletion
    @user = User.find(params[:id])

    if @user.puavoRemovalRequestTime
      @user.puavoRemovalRequestTime = nil
      @user.save
      flash[:notice] = t('flash.user.unmarked_for_deletion')
    else
      flash[:alert] = t('flash.user.not_marked_for_deletion')
    end

    respond_to do |format|
      format.html { redirect_to( user_path(@school, @user) ) }
    end
  end

  def prevent_deletion
    return if redirected_nonowner_user?

    @user = User.find(params[:id])

    @user.puavoDoNotDelete = true
    @user.puavoRemovalRequestTime = nil
    @user.puavoLocked = false   # can't be locked if they cannot be deleted
    @user.puavoEduPersonAccountExpirationTime = nil   # cannot expire either
    @user.save

    flash[:notice] = t('flash.user.deletion_prevented')

    respond_to do |format|
      format.html { redirect_to( user_path(@school, @user) ) }
    end
  end

  private

  def error_message_and_render(format, action, message = nil)
    flash[:alert] = message unless message.nil?

    format.html { render :action => action }
    format.xml  { render :xml => @user.errors, :status => :unprocessable_entity }
  end

  def get_group_list
    @is_owner = is_owner?

    unless @is_owner
      # Don't show groups in schools that this user can't access
      school_filter = Array(current_user.puavoAdminOfSchool || []).map(&:to_s).to_set
    end

    # Partition groups by school. This has to be done with raw searches. Writing
    # "Group.all" is so easy, but so slow... multiple minutes slow in some places.
    school_names = {}

    School.search_as_utf8(filter: '', attributes: ['displayName']).each do |dn, school|
      school_names[dn] = school['displayName'][0]
    end

    # Don't repeatedly call t() when listing potentiall hundreds of groups
    group_types = {
      nil => nil,
      'teaching group' => t('group_type.teaching group'),
      'course group' => t('group_type.course group'),
      'year class' => t('group_type.year class'),
      'administrative group' => t('group_type.administrative group'),
      'archive users' => t('group_type.archive users'),
      'other groups' => t('group_type.other groups'),
    }

    @groups_by_school = {}

    group_attrs = ['puavoId', 'displayName', 'puavoEduGroupType', 'puavoSchool', 'member']

    Group.search_as_utf8(filter: '(objectClass=puavoEduGroup)', attributes: group_attrs).each do |dn, g|
      school_dn = g['puavoSchool'][0]

      next if !@is_owner && !school_filter.include?(school_dn)

      school_name_sort = school_names[school_dn].downcase

      @groups_by_school[school_dn] ||= {
        school_name: school_names[school_dn],
        school_name_sort: school_name_sort,
        groups: []
      }

      @groups_by_school[school_dn][:groups] << {
        id: g['puavoId'][0].to_i,
        name: g['displayName'][0],
        name_sort: "#{school_name_sort} #{g['displayName'][0].downcase}",
        type: group_types[g.fetch('puavoEduGroupType', [nil])[0]],
        member_dn: Array(g['member'] || []).to_set,
      }
    end

    # Sort the groups by name
    @groups_by_school.each do |_, school|
      school[:groups].sort! { |a, b| a[:name_sort] <=> b[:name_sort] }
    end

    # Sort the schools by name
    @groups_by_school = @groups_by_school.values
    @groups_by_school.sort! { |a, b| a[:school_name_sort] <=> b[:school_name_sort] }
  end

    def update_user_groups(user, new_group_ids)
      return if user.nil?

      # Access control. The group list on the page won't include groups in schools
      # non-owners can't access, but do another level of checks here, in case
      # something fails. This also protects against the cases where a non-owner
      # user knows the IDs of the "invisible" groups and manually edits the page
      # to include those group IDs. At least that's the idea here. Never trust
      # user input.
      is_owner = is_owner?
      only_these = Array(current_user.puavoAdminOfSchool || []).map(&:to_s).to_set

      # Figure out what has changed
      current_groups = Array(user.groups || []).collect { |g| g.puavoId.to_i }.to_set
      new_groups = new_group_ids.map(&:to_i).to_set

      remove_groups = current_groups - new_groups
      add_groups = new_groups - current_groups

      # Then apply the changes
      remove_groups.each do |id|
        g = Group.find(id)

        next if !is_owner && !only_these.include?(g.school.dn.to_s)
        g.remove_user(user)
      end

      add_groups.each do |id|
        g = Group.find(id)

        next if !is_owner && !only_these.include?(g.school.dn.to_s)
        g.add_user(user)
      end
    end

    def user_params
      u = params.require(:user).permit(
          :givenName,
          :sn,
          :uid,
          :puavoLocale,
          :puavoEduPersonPersonnelNumber,
          :puavoDateOfBirth,
          :image,
          :puavoLocked,
          :expirationValue,       # won't actually work as expected, see the comment in create()
          :puavoSshPublicKey,
          :puavoExternalId,
          :puavoNotes,
          :new_password,
          :new_password_confirmation,
          :mail=>[],
          :telephoneNumber=>[],
          :puavoEduPersonAffiliation=>[]).to_hash

      if Puavo::Helpers.dob?
        # The HTML date input element returns YYYY-MM-DD values, but LDAP wants a full timestamp
        # so specify a time
        if u['puavoDateOfBirth'] && u['puavoDateOfBirth'] != ''
          u['puavoDateOfBirth'] = Time.parse("#{u['puavoDateOfBirth']}T12:00:00+00:00")
        end
      else
        u.delete('puavoDateOfBirth')
      end

      # deduplicate arrays, as LDAP really does not like duplicate entries...
      u["mail"].uniq! if u.key?("mail")
      u["telephoneNumber"].uniq! if u.key?("telephoneNumber")

      return u
    end

    def get_user(id)
      begin
        return User.find(id)
      rescue ActiveLdap::EntryNotFound => e
        flash[:alert] = t('flash.invalid_user_id', :id => id)
        redirect_to users_path(@school)
        return nil
      end
    end
end
