-- Optional draw-only correction. The native controller and collision stay put.
local K=ContactIK
if K.StopCarryAlignment then K.StopCarryAlignment() end
local enabled=CreateClientConVar("contact_ik_carry_alignment","1",true,false,"Visually bring native carried props into hand reach; collision stays native")
local maxOffset=CreateClientConVar("contact_ik_carry_maxoffset","128",true,false,"Maximum visual carry alignment in model-scaled Source units",0,128)
function K.CarryAlignmentLimit() return math.Clamp(maxOffset:GetFloat(),0,128) end
local states=setmetatable({}, {__mode="k"})
local function release(held,state)
    local drawable=state.drawable or held
    if IsValid(drawable) and drawable.RenderOverride==state.draw then drawable.RenderOverride=nil end
    states[held]=nil
end
function K.ReleaseCarryAlignment(held)
    local state=states[held]
    if state then release(held,state) end
end
-- Discovery runs from Think, outside BuildBonePositions. The visual child can
-- retain matrices from its last translated draw even after the render origin
-- is restored; rebuild them at its native origin before sampling hitboxes.
function K.PrepareCarryVisual(held,visual)
    if not IsValid(held) or not IsValid(visual) or visual:GetRenderOrigin() then return end
    visual:InvalidateBoneCache()
    visual:SetupBones()
end
function K.CarryAlignmentAvailable(held,visual)
    local drawable=IsValid(visual) and visual or held
    if not enabled:GetBool() or not IsValid(held) or not IsValid(drawable) or drawable:GetRenderOrigin() then return false end
    local state=states[held]
    if state and state.drawable~=drawable then return false end
    return drawable.RenderOverride==nil or state~=nil and drawable.RenderOverride==state.draw
end
function K.CarryAlignmentAssists(held,visual)
    local state=states[held]
    return state~=nil and state.drawable==(IsValid(visual) and visual or held)
        and (state.clearFraction or 0)>.01 and K.CarryAlignmentAvailable(held,visual)
end
local function desiredOffset(held,state)
    local ent=state.owner
    local point=held:LocalToWorld(state.localPoint)
    local normal=(held:LocalToWorld(state.localPoint+state.localNormal)-point):GetNormalized()
    local tangent=(held:LocalToWorld(state.localPoint+state.localTangent)-point):GetNormalized()
    local wrist=K.TargetWrist(ent,state.arm,point,normal,tangent,state.profile)
    local delta=wrist-K.SubjectToWorld(ent,state.rootLocal)
    return -delta:GetNormalized()*math.Clamp(delta:Length()-state.reach+2*state.scale,0,state.limit)
end
local function advance(held,state)
    local owner=state.owner
    local active=enabled:GetBool() and IsValid(owner) and K.NativeCarriedEntity(owner)==held
        and K.PassiveReports[owner] and K.PassiveEligibility(owner,true)
    if active then state.releasedAt=nil state.desired=desiredOffset(held,state)*(state.clearFraction or 1)
    elseif not state.releasedAt then state.releasedAt=CurTime()end
    -- Ease acquisition/release, not the native motion of an established hold.
    if state.frame~=FrameNumber() then
        state.frame=FrameNumber()
        state.strength=Lerp(1-math.exp(-18*FrameTime()),state.strength or 0,active and 1 or 0)
    end
    state.offset=(state.desired or Vector())*(state.strength or 0)
    return state.offset
end
function K.CarryAlignedPoint(held,point)
    local state=states[held]
    local drawable=state and state.drawable
    if state and IsValid(drawable) and drawable.RenderOverride==state.draw and not drawable:GetRenderOrigin() then return point+advance(held,state) end
    return point
end
function K.RecordCarryPalm(ent,held,index,palm,target,weight)
    local state=states[held]
    if not state or state.owner~=ent or not state.armMask[index] then return end
    state.palms=state.palms or {}
    local origin=held:GetPos()
    state.palms[index]={error=held:WorldToLocal(origin+palm-target)-held:WorldToLocal(origin),
        weight=math.Clamp(((weight or 0)-.85)/.15,0,1),time=CurTime()}
end
function K.CarryRenderedPoint(held,point)
    local state=states[held]
    local drawable=state and state.drawable
    if not state or not IsValid(drawable) or drawable.RenderOverride~=state.draw or drawable:GetRenderOrigin() then return point end
    local nominal=advance(held,state)
    if not state.releasedAt then
        local correction=Vector()local count=0 local origin=held:GetPos()
        for index,sample in pairs(state.palms or {})do
            if state.armMask[index] and CurTime()-sample.time<.1 then
                correction=correction+(held:LocalToWorld(sample.error)-origin)*sample.weight count=count+1
            end
        end
        if count>0 then correction=correction/count end
        -- Translation that best fits the solved palms, bounded so an entering
        -- arm or an obstructed pose cannot drag the prop across the body.
        if correction:Length()>4*state.scale then correction=correction:GetNormalized()*4*state.scale end
        state.correction=correction
    end
    local offset=nominal+(state.correction or Vector())*(state.strength or 0)
    if offset:Length()>state.limit then offset=offset:GetNormalized()*state.limit end
    return point+offset
end
function K.UpdateCarryAlignment(ent,held,contacts)
    local visual
    for _,c in pairs(contacts) do if IsValid(c.carryVisual) then visual=c.carryVisual break end end
    local old=states[held]
    if old and old.drawable~=(visual or held) then release(held,old) end
    if not K.CarryAlignmentAvailable(held,visual) then return 0 end
    local drawable=visual or held
    local carry={}
    for index,c in pairs(contacts)do
        if c.entity==held and c.role=="carry" and c.localPoint and (not c.lostAt or K.PassiveContactWeight(c)>.15)then carry[index]=c end
    end
    contacts=carry if not next(contacts)then return 0 end
    local state=states[held]
    if drawable:GetRenderOrigin() or drawable.RenderOverride and (not state or drawable.RenderOverride~=state.draw) then return 0 end
    local chosen=state and contacts[state.arm]
    if not chosen then for _,c in pairs(contacts) do if not chosen or c.score<chosen.score then chosen=c end end end
    local a=K.SensingArm(ent,chosen.arm)if not a then return 0 end
    local spec={owner=ent,arm=chosen.arm,localPoint=chosen.localPoint,localNormal=chosen.localNormal,
        localTangent=chosen.localTangent,rootLocal=K.SubjectToLocal(ent,a.root),reach=a.reach,
        scale=ent:GetModelScale(),limit=K.CarryAlignmentLimit()*ent:GetModelScale(),profile=K.HandProfile(ent,chosen.arm),armMask={[1]=contacts[1]~=nil,[2]=contacts[2]~=nil}}
    local desired=desiredOffset(held,spec)
    local traces=0
    local clearFraction=1
    if desired:LengthSqr()>.001 then
        local origin=held:GetPos()local low,high=chosen.carryBoundsLow,chosen.carryBoundsHigh
        if not low or not high then low,high=drawable:WorldSpaceAABB() end
        local tr=util.TraceHull({start=origin,endpos=origin+desired,mins=low-origin,maxs=high-origin,
            filter={ent,held,drawable},mask=MASK_SOLID})
        clearFraction=tr.StartSolid and 0 or math.max((tr.Fraction or 1)-.02,0)
        desired=desired*clearFraction traces=1
    end
    if not state then
        if desired:LengthSqr()<.001 then return traces end
        state={offset=Vector(),strength=0,drawable=drawable}
        state.draw=function(subject)
            if subject:GetRenderOrigin() then return subject:DrawModel() end
            -- SetRenderOrigin also changes GetPos while drawing. Restore it
            -- even on an error; no origin override survives this callback.
            subject:SetRenderOrigin(K.CarryRenderedPoint(held,subject:GetPos()))
            subject:InvalidateBoneCache()
            local ok,err=pcall(subject.DrawModel,subject)
            subject:SetRenderOrigin(nil)subject:InvalidateBoneCache()
            if not ok then release(held,state)ErrorNoHalt(tostring(err).."\n")end
        end
        states[held]=state drawable.RenderOverride=state.draw
    end
    if state.owner~=ent then state.palms,state.correction=nil,nil end
    for key,value in pairs(spec)do state[key]=value end
    state.desired,state.clearFraction=desired,clearFraction
    return traces
end

function K.StopCarryAlignment(keepHook)
    if not keepHook then hook.Remove("Think","ContactIK.CarryAlignment")end
    for held,state in pairs(states) do release(held,state)end
end
hook.Add("Think","ContactIK.CarryAlignment",function()
    for held,state in pairs(states) do
        if not IsValid(held) or not IsValid(state.drawable) or state.drawable.RenderOverride~=state.draw then release(held,state)
        else
            advance(held,state)
            if state.releasedAt and (state.offset:LengthSqr()<.0001 or CurTime()-state.releasedAt>1) then release(held,state)end
        end
    end
end)
